// Unit testbench for load_buffer. Spec: wiki Memory.md, "Load buffer:
// interface do bloco" and "Load buffer".
//
// Same scheme as store_buffer_tb: drive inputs 1 time unit after the edge,
// check the outputs of the current cycle, tick() to cross an edge.
//
// The testbench plays the neighbours:
//   Dispatch       : drives lb_alloc.
//   Load pipeline  : drives the execution port (ex_*), with the store buffer
//                    search result, and takes reissued loads (reissue_ready).
//   Store buffer   : drives ret_valid / ret_idx (a store left).
//   AGU (store)    : drives sx_* (a store executed).
//   ROB            : drives ld_commit.
//
// Cases:
//   L1  reset                          L8  violation check
//   L2  reservation                    L9  violation with the load of the
//   L3  execution: memory, forwarding,     same cycle
//       partial cover                  L10 commit
//   L4  wakeup and reissue             L11 flush
//   L5  store leaves in the cycle the  L12 full buffer and wrap
//       load decides to wait
//   L6  wakeup needs the wrap bit too
//   L7  reissue: oldest first
//   L13 reissue taken: not offered again, even when it waits again at once
//   L14 registered offer dropped by flush and reset; a held offer is kept
//
// Reissue is chosen one cycle ahead: a load ready at an edge is offered from
// the next cycle on, never in the cycle it becomes ready.
module load_buffer_tb;
  import execute_pkg::*;

  localparam int W        = 3;
  localparam int LB_CNT_W = $clog2(LB_ENTRIES + 1);

  // ---------------------------------------------------------------------------
  // DUT ports
  // ---------------------------------------------------------------------------
  logic clk = 1'b0, reset, flush;

  logic [W-1:0]        lb_alloc;
  logic [LB_CNT_W-1:0] lb_free;
  lb_ptr_t             lb_tail;

  logic                ex_valid;
  lsq_idx_t            ex_idx;
  xlen_t               ex_addr;
  exec_op_t            ex_op;
  sb_ptr_t             ex_color;
  tag_t                ex_dst_tag;
  age_t                ex_age;
  logic                ex_fw_match, ex_fw_full;
  sb_ptr_t             ex_fw_idx;
  logic                ex_done;

  logic                ret_valid;
  sb_ptr_t             ret_idx;

  logic                reissue_valid, reissue_ready;
  lsq_idx_t            reissue_idx;
  xlen_t               reissue_addr;
  exec_op_t            reissue_op;
  sb_ptr_t             reissue_color;
  tag_t                reissue_dst_tag;
  age_t                reissue_age;

  logic                sx_valid;
  xlen_t               sx_addr;
  exec_op_t            sx_op;
  age_t                sx_age;
  logic                viol_valid;
  age_t                viol_age;

  logic [W-1:0]        ld_commit;

  initial forever #5 clk = ~clk;

  load_buffer #(.W(W)) dut (.*);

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

  function automatic lsq_idx_t lb(logic w, int i);
    return lsq_idx_t'({w, (LB_PTR_W-1)'(i)});
  endfunction

  function automatic sb_ptr_t sb(logic w, int i);
    return {w, (SB_PTR_W-1)'(i)};
  endfunction

  // ---------------------------------------------------------------------------
  // Neighbours
  // ---------------------------------------------------------------------------
  task automatic idle();
    flush       = 1'b0;
    lb_alloc    = '0;
    ex_valid    = 1'b0;
    ex_idx      = '0;
    ex_addr     = '0;
    ex_op       = AGU_LD;
    ex_color    = '0;
    ex_dst_tag  = '0;
    ex_age      = '0;
    ex_fw_match = 1'b0;
    ex_fw_full  = 1'b0;
    ex_fw_idx   = '0;
    ret_valid   = 1'b0;
    ret_idx     = '0;
    reissue_ready    = 1'b1;
    sx_valid    = 1'b0;
    sx_addr     = '0;
    sx_op       = AGU_SD;
    sx_age      = '0;
    ld_commit   = '0;
  endtask

  task automatic do_reset();
    idle();
    reset = 1'b1;
    tick();
    reset = 1'b0;
  endtask

  task automatic alloc(int n);
    lb_alloc = W'((1 << n) - 1);
    tick();
    lb_alloc = '0;
  endtask

  // Drives one load execution for the next edge (does not tick). The store
  // buffer search answer: 0 none, 1 full cover, 2 partial cover by store fwi.
  task automatic set_ex(lsq_idx_t idx, xlen_t addr, exec_op_t op, age_t age, tag_t dst,
                        int fw, sb_ptr_t fwi);
    ex_valid    = 1'b1;
    ex_idx      = idx;
    ex_addr     = addr;
    ex_op       = op;
    ex_age      = age;
    ex_dst_tag  = dst;
    ex_color    = sb(1'b0, 3);
    ex_fw_match = (fw != 0);
    ex_fw_full  = (fw == 1);
    ex_fw_idx   = fwi;
  endtask

  task automatic exec(lsq_idx_t idx, xlen_t addr, exec_op_t op, age_t age, tag_t dst,
                      int fw, sb_ptr_t fwi);
    set_ex(idx, addr, op, age, dst, fw, fwi);
    tick();
    ex_valid = 1'b0;
  endtask

  task automatic set_store(xlen_t addr, exec_op_t op, age_t age);
    sx_valid = 1'b1;
    sx_addr  = addr;
    sx_op    = op;
    sx_age   = age;
  endtask

  task automatic leave(sb_ptr_t idx);
    ret_valid = 1'b1;
    ret_idx   = idx;
    tick();
    ret_valid = 1'b0;
  endtask

  // ---------------------------------------------------------------------------
  // Cases
  // ---------------------------------------------------------------------------
  initial begin
    checks = 0;

    // L1: after reset the buffer is empty.
    cur = "L1 reset";
    do_reset();
    chk(lb_free    === LB_CNT_W'(16), "16 free entries");
    chk(lb_tail    === lb(1'b0, 0),   "tail at entry 0");
    chk(reissue_valid   === 1'b0,          "nothing to reissue");
    chk(viol_valid === 1'b0,          "no violation");

    // L2: reservations of a bundle; the mask counts, not the slot positions.
    cur = "L2 reservation";
    do_reset();
    lb_alloc = 3'b111;
    settle();
    chk(lb_free === LB_CNT_W'(16), "free counts the start of the cycle");
    tick();
    lb_alloc = 3'b101;
    tick();
    lb_alloc = '0;
    chk(lb_free === LB_CNT_W'(11), "five reserved");
    chk(lb_tail === lb(1'b0, 5),   "tail after the five");

    // L3: three executions. No overlapping older store: reads memory, done.
    // Full cover: forwarding, done. Partial cover: waits, not done.
    cur = "L3 execution";
    do_reset();
    alloc(3);
    set_ex(lb(1'b0, 0), 64'h8000, AGU_LD, 8'd10, 6'd20, 0, '0);
    settle();
    chk(ex_done === 1'b1, "no older store overlaps: the load finishes");
    tick();
    set_ex(lb(1'b0, 1), 64'h8008, AGU_LW, 8'd11, 6'd21, 1, sb(1'b0, 2));
    settle();
    chk(ex_done === 1'b1, "full cover: forwarding, the load finishes");
    tick();
    set_ex(lb(1'b0, 2), 64'h8010, AGU_LD, 8'd12, 6'd22, 2, sb(1'b0, 4));
    settle();
    chk(ex_done === 1'b0, "partial cover: the load waits");
    tick();
    ex_valid = 1'b0;
    chk(reissue_valid === 1'b0, "the waiting load is not offered before its store leaves");

    // L4: the store the load waits for leaves; the load is offered for
    // reissue with what it needs, held while reissue_ready = 0, then re-executes.
    cur = "L4 wakeup and reissue";
    // continues from L3: entry 2 waits for store (0, 4)
    leave(sb(1'b0, 3));
    chk(reissue_valid === 1'b0, "another store left: still waiting");
    leave(sb(1'b0, 4));
    chk(reissue_valid === 1'b0, "ready, but chosen this cycle: not offered yet");
    tick();
    chk(reissue_valid   === 1'b1,          "its store left: offered for reissue");
    chk(reissue_idx     === lb(1'b0, 2),   "reissue_idx: its load buffer entry");
    chk(reissue_addr    === 64'h8010,      "reissue_addr");
    chk(reissue_op      === AGU_LD,        "reissue_op");
    chk(reissue_dst_tag === 6'd22,         "reissue_dst_tag");
    chk(reissue_age     === 8'd12,         "reissue_age");
    chk(reissue_color   === sb(1'b0, 3),   "reissue_color");
    reissue_ready = 1'b0;
    tick();
    chk(reissue_valid === 1'b1 && reissue_idx === lb(1'b0, 2), "held, same load");
    reissue_ready = 1'b1;
    tick();
    chk(reissue_valid === 1'b0, "reissued exactly once");
    set_ex(lb(1'b0, 2), 64'h8010, AGU_LD, 8'd12, 6'd22, 0, '0);
    settle();
    chk(ex_done === 1'b1, "re-executed after the store left: reads memory");
    tick();
    ex_valid = 1'b0;
    chk(reissue_valid === 1'b0, "nothing else to reissue");

    // L5: the load decides to wait in the very cycle its store leaves: it
    // must not wait for a store that never leaves again.
    cur = "L5 same-cycle leave";
    do_reset();
    alloc(1);
    set_ex(lb(1'b0, 0), 64'h8020, AGU_LD, 8'd30, 6'd5, 2, sb(1'b0, 7));
    ret_valid = 1'b1;
    ret_idx   = sb(1'b0, 7);
    settle();
    chk(ex_done === 1'b0, "still not done: the memory read of this cycle misses the write");
    tick();
    idle();
    chk(reissue_valid === 1'b0, "ready at once, chosen this cycle");
    tick();
    chk(reissue_valid === 1'b1 && reissue_idx === lb(1'b0, 0), "offered on the next cycle");

    // L6: a store with the same index but the other wrap bit is another
    // store: it does not wake the load.
    cur = "L6 wrap bit";
    do_reset();
    alloc(1);
    exec(lb(1'b0, 0), 64'h8030, AGU_LD, 8'd40, 6'd6, 2, sb(1'b1, 5));
    leave(sb(1'b0, 5));
    chk(reissue_valid === 1'b0, "index 5 of the other lap: still waiting");
    leave(sb(1'b1, 5));
    tick();
    chk(reissue_valid === 1'b1, "the right store: woken");

    // L7: two waiting loads wake together; the older (by age) is offered
    // first, even at a higher entry index.
    cur = "L7 oldest first";
    do_reset();
    alloc(2);
    exec(lb(1'b0, 0), 64'h8040, AGU_LD, 8'd51, 6'd7, 2, sb(1'b0, 1));   // younger, entry 0
    exec(lb(1'b0, 1), 64'h8048, AGU_LD, 8'd50, 6'd8, 2, sb(1'b0, 1));   // older,   entry 1
    leave(sb(1'b0, 1));
    tick();
    chk(reissue_valid === 1'b1 && reissue_age === 8'd50 && reissue_idx === lb(1'b0, 1), "the older first");
    tick();
    chk(reissue_valid === 1'b1 && reissue_age === 8'd51 && reissue_idx === lb(1'b0, 0), "then the younger");
    tick();
    chk(reissue_valid === 1'b0, "each offered once");

    // L8: violation check when a store executes. A: LD 0x8100, age 10.
    // B: LW 0x8200 (bytes 0..3), age 20. C: waits (has not read), age 30.
    cur = "L8 violation";
    do_reset();
    alloc(3);
    exec(lb(1'b0, 0), 64'h8100, AGU_LD, 8'd10, 6'd9,  0, '0);
    exec(lb(1'b0, 1), 64'h8200, AGU_LW, 8'd20, 6'd10, 0, '0);
    exec(lb(1'b0, 2), 64'h8300, AGU_LD, 8'd30, 6'd11, 2, sb(1'b0, 0));
    set_store(64'h8100, AGU_SD, 8'd15);
    settle();
    chk(viol_valid === 1'b0, "store younger than A: A read before it legally");
    set_store(64'h8100, AGU_SD, 8'd5);
    settle();
    chk(viol_valid === 1'b1 && viol_age === 8'd5, "store older than A, same bytes: violation");
    set_store(64'h8204, AGU_SW, 8'd15);
    settle();
    chk(viol_valid === 1'b0, "same doubleword as B, other bytes: no violation");
    set_store(64'h8202, AGU_SB, 8'd15);
    settle();
    chk(viol_valid === 1'b1 && viol_age === 8'd15, "a byte inside B: violation");
    set_store(64'h8300, AGU_SD, 8'd25);
    settle();
    chk(viol_valid === 1'b0, "C is waiting, has not read: no violation");
    set_store(64'h8100, AGU_SD, 8'd250);
    settle();
    chk(viol_valid === 1'b1 && viol_age === 8'd250,
        "store age 250 is older than load age 10 across the wrap: violation");
    sx_valid = 1'b0;
    settle();
    chk(viol_valid === 1'b0, "no store, no violation");

    // L9: a store and an overlapping younger load execute in the same cycle:
    // neither search sees the other, so the load buffer flags it.
    cur = "L9 same-cycle load and store";
    do_reset();
    alloc(1);
    set_ex(lb(1'b0, 0), 64'h8400, AGU_LW, 8'd61, 6'd12, 0, '0);
    set_store(64'h8400, AGU_SW, 8'd60);
    settle();
    chk(viol_valid === 1'b1 && viol_age === 8'd60, "younger load finishing now: violation");
    ex_age = 8'd59;
    settle();
    chk(viol_valid === 1'b0, "older load: no violation");
    ex_age      = 8'd61;
    ex_fw_match = 1'b1;
    ex_fw_full  = 1'b0;
    settle();
    chk(viol_valid === 1'b0, "the load waits (has not read): no violation");
    tick();
    idle();

    // L10: commits free entries from the head, in order; loads may commit
    // several per cycle.
    cur = "L10 commit";
    do_reset();
    alloc(3);
    exec(lb(1'b0, 0), 64'h8500, AGU_LD, 8'd70, 6'd13, 0, '0);
    exec(lb(1'b0, 1), 64'h8508, AGU_LD, 8'd71, 6'd14, 0, '0);
    exec(lb(1'b0, 2), 64'h8510, AGU_LD, 8'd72, 6'd15, 0, '0);
    ld_commit = 3'b011;
    tick();
    ld_commit = '0;
    chk(lb_free === LB_CNT_W'(15), "two committed");
    set_store(64'h8500, AGU_SD, 8'd60);
    settle();
    chk(viol_valid === 1'b0, "a committed load is gone from the check");
    set_store(64'h8510, AGU_SD, 8'd60);
    settle();
    chk(viol_valid === 1'b1, "the remaining load is still checked");
    sx_valid  = 1'b0;
    ld_commit = 3'b001;
    tick();
    ld_commit = '0;
    chk(lb_free === LB_CNT_W'(16), "all committed");

    // L11: flush frees every entry without commit, waiting ones included,
    // after the commit of the same cycle; nothing is offered in the flush cycle.
    cur = "L11 flush";
    do_reset();
    alloc(3);
    exec(lb(1'b0, 0), 64'h8600, AGU_LD, 8'd80, 6'd16, 0, '0);
    exec(lb(1'b0, 1), 64'h8608, AGU_LD, 8'd81, 6'd17, 2, sb(1'b0, 9));
    leave(sb(1'b0, 9));
    reissue_ready = 1'b0;
    tick();
    chk(reissue_valid === 1'b1, "the waiting load is ready");
    flush     = 1'b1;
    ld_commit = 3'b001;
    settle();
    chk(reissue_valid === 1'b0, "no reissue in the flush cycle");
    tick();
    flush     = 1'b0;
    ld_commit = '0;
    chk(lb_free === LB_CNT_W'(16), "all free");
    chk(lb_tail === lb(1'b0, 1),   "tail at the head, after the committed load");
    chk(reissue_valid === 1'b0,         "nothing left to reissue");
    set_store(64'h8608, AGU_SD, 8'd1);
    settle();
    chk(viol_valid === 1'b0, "flushed loads are gone from the check");
    sx_valid = 1'b0;
    reissue_ready = 1'b1;

    // L12: sixteen reservations fill the buffer; the tail wraps.
    cur = "L12 full";
    do_reset();
    for (int k = 0; k < 5; k++) alloc(3);
    alloc(1);
    chk(lb_free === LB_CNT_W'(0), "full");
    chk(lb_tail === lb(1'b1, 0),  "tail wrapped, wrap bit set");
    for (int k = 0; k < 16; k++)
      exec(lb(1'b0, k), 64'h8700 + 8 * k, AGU_LD, age_t'(k), 6'd1, 0, '0);
    for (int k = 0; k < 5; k++) begin
      ld_commit = 3'b111;
      tick();
    end
    ld_commit = 3'b001;
    tick();
    ld_commit = '0;
    chk(lb_free === LB_CNT_W'(16), "empty again");
    alloc(1);
    chk(lb_tail === lb(1'b1, 1), "next lap");

    // L13: hazard (a). A (age 90, entry 0) and B (age 91, entry 1) are ready;
    // A is offered and taken, and in the same edge re-executes and waits
    // again for a store that leaves in that cycle, so it is ready again at
    // once. The choice made in the cycle A was taken skipped A: B is offered
    // next, A only after B, and each offer is taken exactly once.
    cur = "L13 taken, ready again";
    do_reset();
    alloc(2);
    exec(lb(1'b0, 0), 64'h8800, AGU_LD, 8'd90, 6'd18, 2, sb(1'b0, 2));
    exec(lb(1'b0, 1), 64'h8808, AGU_LD, 8'd91, 6'd19, 2, sb(1'b0, 2));
    leave(sb(1'b0, 2));
    tick();
    chk(reissue_valid === 1'b1 && reissue_idx === lb(1'b0, 0), "A, the older, offered first");
    // the load pipe takes A and executes it in the same cycle (ex_* = A)
    set_ex(lb(1'b0, 0), 64'h8800, AGU_LD, 8'd90, 6'd18, 2, sb(1'b0, 6));
    ret_valid = 1'b1;
    ret_idx   = sb(1'b0, 6);
    tick();
    idle();
    chk(reissue_valid === 1'b1 && reissue_idx === lb(1'b0, 1) && reissue_age === 8'd91,
        "B next: A, taken last cycle, was not chosen again");
    tick();
    chk(reissue_valid === 1'b1 && reissue_idx === lb(1'b0, 0) && reissue_age === 8'd90,
        "A again: its second wait, after B");
    tick();
    chk(reissue_valid === 1'b0, "both taken, nothing offered twice");
    tick();
    chk(reissue_valid === 1'b0, "still nothing");

    // L14: hazard (b) and (c). A flush in the cycle a load is chosen drops the
    // choice; a reset drops a held offer. An offer still valid and not taken
    // is kept even when an older load becomes ready (it is chosen right after).
    cur = "L14 registered offer";
    do_reset();
    alloc(2);
    exec(lb(1'b0, 0), 64'h8900, AGU_LD, 8'd100, 6'd20, 2, sb(1'b0, 3));
    // the store leaves now (wakeup edge), and the next cycle chooses the load
    leave(sb(1'b0, 3));
    flush = 1'b1;
    settle();
    chk(reissue_valid === 1'b0, "flush in the cycle of the choice: no offer");
    tick();
    flush = 1'b0;
    chk(reissue_valid === 1'b0, "the choice made during the flush is dropped");
    tick();
    chk(reissue_valid === 1'b0, "and nothing comes later");
    // the same entry, a new load after the flush: offered with its own data
    alloc(1);
    exec(lb(1'b0, 0), 64'h8a00, AGU_LW, 8'd110, 6'd21, 2, sb(1'b0, 4));
    leave(sb(1'b0, 4));
    reissue_ready = 1'b0;
    tick();
    chk(reissue_valid === 1'b1 && reissue_addr === 64'h8a00 && reissue_op === AGU_LW &&
        reissue_age === 8'd110 && reissue_dst_tag === 6'd21, "new load, new payload");
    // held offer (age 110, entry 0); an older load (age 105, entry 1) wakes
    alloc(1);
    exec(lb(1'b0, 1), 64'h8a08, AGU_LD, 8'd105, 6'd22, 2, sb(1'b0, 5));
    leave(sb(1'b0, 5));
    tick();
    chk(reissue_valid === 1'b1 && reissue_age === 8'd110, "the held offer is kept");
    reissue_ready = 1'b1;
    tick();
    chk(reissue_valid === 1'b1 && reissue_age === 8'd105 && reissue_idx === lb(1'b0, 1),
        "the older one right after");
    // a held offer at reset
    tick();
    chk(reissue_valid === 1'b0, "entry 1 taken; nothing else ready");
    reissue_ready = 1'b0;
    exec(lb(1'b0, 1), 64'h8a08, AGU_LD, 8'd105, 6'd22, 2, sb(1'b0, 6));
    leave(sb(1'b0, 6));
    tick();
    chk(reissue_valid === 1'b1, "offered and held");
    reset = 1'b1;
    settle();
    tick();
    reset = 1'b0;
    chk(reissue_valid === 1'b0, "reset drops the held offer");
    tick();
    chk(reissue_valid === 1'b0, "and nothing comes later");
    reissue_ready = 1'b1;

    $display("PASS load_buffer_tb (%0d checks)", checks);
    $finish;
  end

  initial begin #100000; $fatal(1, "load_buffer_tb: timeout"); end

endmodule
