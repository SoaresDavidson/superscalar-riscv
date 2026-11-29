// Load buffer (wiki decision 17). Keeps every load from dispatch to commit, in
// program order: reserved at dispatch, then finished (it read its data, from
// memory or by forwarding) or waiting (an older store covers only part of its
// bytes). It flags memory-order violations when a store executes, and offers
// the waiting loads for reissue once the store they wait for leaves the store
// buffer. It never reads memory nor returns data: the load pipeline does that.
// Spec: wiki Memory.md, "Load buffer: interface do bloco" and "Load buffer".
//
// Two pointers, each an index counted modulo LB_ENTRIES plus a wrap bit
// (lb_ptr_t, execute_pkg): tail (next entry to reserve) and head (oldest
// load, next to commit). Valid entries go from head to tail - 1. Loads commit
// in order, several per cycle.
//
// The ent_ prefix marks a per-entry array: ent_x[i] is field x of entry i.
module load_buffer
  import execute_pkg::*;
#(
    parameter  int W        = 3,   // bundle width: reservations and commits per cycle
    localparam int LB_CNT_W = $clog2(LB_ENTRIES + 1),
    localparam int N        = LB_ENTRIES
) (
    input  logic clk,
    input  logic reset,
    input  logic flush,                  // drops every load without commit

    // Dispatch
    input  logic [W-1:0]        lb_alloc,
    output logic [LB_CNT_W-1:0] lb_free,
    output lb_ptr_t             lb_tail,

    // Load execution (from the load AGU or a reissue), with the store
    // buffer search answer for it
    input  logic                ex_valid,
    input  lsq_idx_t            ex_idx,
    input  xlen_t               ex_addr,
    input  exec_op_t            ex_op,
    input  sb_ptr_t             ex_color,
    input  tag_t                ex_dst_tag,
    input  age_t                ex_age,
    input  logic                ex_fw_match,
    input  logic                ex_fw_full,
    input  sb_ptr_t             ex_fw_idx,
    output logic                ex_done,     // the load finishes this cycle

    // A store left the store buffer
    input  logic                ret_valid,
    input  sb_ptr_t             ret_idx,

    // Reissue: the oldest load ready to execute again
    output logic                rq_valid,
    input  logic                rq_ready,
    output lsq_idx_t            rq_idx,
    output xlen_t               rq_addr,
    output exec_op_t            rq_op,
    output sb_ptr_t             rq_color,
    output tag_t                rq_dst_tag,
    output age_t                rq_age,

    // Store execution (from the store AGU) and the violation it may cause
    input  logic                sx_valid,
    input  xlen_t               sx_addr,
    input  exec_op_t            sx_op,
    input  age_t                sx_age,
    output logic                viol_valid,
    output age_t                viol_age,

    // ROB
    input  logic [W-1:0]        ld_commit
);

  localparam logic [1:0] S_FREE = 2'd0;
  localparam logic [1:0] S_RES  = 2'd1;   // reserved, or reissued and not executed yet
  localparam logic [1:0] S_WAIT = 2'd2;   // executed, waiting for an older store to leave
  localparam logic [1:0] S_FIN  = 2'd3;   // read its data: checked for violations

  // ---------------------------------------------------------------------------
  // Helpers. Selects stay inside functions or continuous assigns (Icarus).
  // ---------------------------------------------------------------------------
  // The helpers take a whole pointer or address and use only part of it.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic int unsigned idx_of(lb_ptr_t p);
    return int'(p[LB_PTR_W-2:0]);
  endfunction

  // Position on the 2N circle: index, plus N on odd laps.
  function automatic int unsigned ord(lb_ptr_t p);
    return idx_of(p) + (p[LB_PTR_W-1] ? N : 0);
  endfunction

  // How far a is after b, in entries (0..2N-1).
  function automatic int unsigned ptr_dist(lb_ptr_t a, lb_ptr_t b);
    return (ord(a) + 2 * N - ord(b)) % (2 * N);
  endfunction

  // Bytes of the doubleword that an access touches.
  function automatic logic [7:0] byte_mask(xlen_t a, exec_op_t op);
    logic [7:0] m;
    case (op)
      AGU_LB, AGU_LBU, AGU_SB: m = 8'b0000_0001;
      AGU_LH, AGU_LHU, AGU_SH: m = 8'b0000_0011;
      AGU_LW, AGU_LWU, AGU_SW: m = 8'b0000_1111;
      default:                 m = 8'b1111_1111;
    endcase
    return m << a[2:0];
  endfunction

  // Doubleword number: the address without its 3 low bits (byte in the word).
  function automatic logic [XLEN-4:0] dw_of(xlen_t a);
    return a[XLEN-1:3];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------
  lb_ptr_t    head, tail;
  logic [1:0] ent_state   [N];
  logic       ent_ready   [N];   // waiting, and its store has left: reissue it
  xlen_t      ent_addr    [N];
  exec_op_t   ent_op      [N];
  sb_ptr_t    ent_color   [N];
  tag_t       ent_dst_tag [N];
  age_t       ent_age     [N];
  sb_ptr_t    ent_wait    [N];   // the store a waiting load waits for

  int unsigned used_entries;   // reserved, waiting or finished (0..N)
  assign used_entries = ptr_dist(tail, head);
  assign lb_free      = LB_CNT_W'(N - used_entries);
  assign lb_tail      = tail;

  // ---------------------------------------------------------------------------
  // Execution: the load finishes unless an older store covers only part of it
  // ---------------------------------------------------------------------------
  assign ex_done = !(ex_fw_match && !ex_fw_full);

  // A load that decides to wait in the cycle its store leaves would wait for
  // a store that never leaves again: it is ready for reissue at once (the
  // memory read of this cycle does not see that store's write).
  logic ex_wake_now;
  assign ex_wake_now = ret_valid && (ex_fw_idx == ret_idx);

  // ---------------------------------------------------------------------------
  // Per-entry views, by genvar (Icarus: no variable index followed by a
  // second select)
  // ---------------------------------------------------------------------------
  logic [7:0] st_mask;
  logic [XLEN-4:0] st_dw;      // doubleword number (address >> 3), as in store_buffer
  assign st_mask = byte_mask(sx_addr, sx_op);
  assign st_dw   = dw_of(sx_addr);

  logic ent_viol [N];   // a finished load younger than the store overlaps it
  logic ent_wake [N];   // a waiting load whose store leaves now
  logic ent_rq   [N];   // ready for reissue

  for (genvar i = 0; i < N; i++) begin : g_view
    logic [7:0]      m;
    logic [XLEN-4:0] dw;
    assign m  = byte_mask(ent_addr[i], ent_op[i]);
    assign dw = dw_of(ent_addr[i]);
    assign ent_viol[i] = (ent_state[i] == S_FIN) && age_is_younger(ent_age[i], sx_age) &&
                         (dw == st_dw) && ((m & st_mask) != '0);
    assign ent_wake[i] = (ent_state[i] == S_WAIT) && ret_valid && (ent_wait[i] == ret_idx);
    assign ent_rq[i]   = (ent_state[i] == S_WAIT) && ent_ready[i];
  end

  // ---------------------------------------------------------------------------
  // Violation: an older store executes after a younger load read. The load
  // finishing in this same cycle is checked too: neither search sees the other.
  // ---------------------------------------------------------------------------
  logic ex_viol;
  logic [XLEN-4:0] ex_dw;
  assign ex_dw   = dw_of(ex_addr);
  assign ex_viol = ex_valid && ex_done && age_is_younger(ex_age, sx_age) &&
                   (ex_dw == st_dw) && ((byte_mask(ex_addr, ex_op) & st_mask) != '0);

  logic any_viol;
  always_comb begin
    any_viol = ex_viol;
    for (int i = 0; i < N; i++)
      if (ent_viol[i]) any_viol = 1'b1;
  end

  assign viol_valid = sx_valid && !flush && any_viol;
  assign viol_age   = sx_age;

  // ---------------------------------------------------------------------------
  // Reissue: the oldest ready load (no break: an entry replaces the best so
  // far when the best is younger than it)
  // ---------------------------------------------------------------------------
  logic        rq_found;
  int unsigned rq_best;

  always_comb begin
    rq_found = 1'b0;
    rq_best  = 0;
    for (int i = 0; i < N; i++)
      if (ent_rq[i] && (!rq_found || age_is_younger(ent_age[rq_best], ent_age[i]))) begin
        rq_found = 1'b1;
        rq_best  = i;
      end
  end

  assign rq_valid   = rq_found && !flush;
  assign rq_idx     = lsq_idx_t'({head[LB_PTR_W-1] ^ (rq_best < idx_of(head)),
                                  (LB_PTR_W-1)'(rq_best)});
  assign rq_addr    = ent_addr[rq_best];
  assign rq_op      = ent_op[rq_best];
  assign rq_color   = ent_color[rq_best];
  assign rq_dst_tag = ent_dst_tag[rq_best];
  assign rq_age     = ent_age[rq_best];

  // ---------------------------------------------------------------------------
  // Update
  // ---------------------------------------------------------------------------
  int unsigned n_alloc, n_commit;
  always_comb begin
    n_alloc  = 0;
    n_commit = 0;
    for (int k = 0; k < W; k++) begin
      n_alloc  = n_alloc  + lb_alloc[k];
      n_commit = n_commit + ld_commit[k];
    end
  end

  lb_ptr_t head_next;
  assign head_next = lb_ptr_add(head, n_commit);

  logic [LB_PTR_W-2:0] ex_i;   // entry of the executing load
  assign ex_i = (LB_PTR_W-1)'(idx_of(lb_ptr_t'(ex_idx)));

  always_ff @(posedge clk) begin
    if (reset) begin
      head <= '0;
      tail <= '0;
      for (int i = 0; i < N; i++) begin
        ent_state[i] <= S_FREE;
        ent_ready[i] <= 1'b0;
      end
    end else begin
      // Commit: the oldest loads leave.
      for (int j = 0; j < W; j++)
        if (j < n_commit) ent_state[idx_of(lb_ptr_add(head, j))] <= S_FREE;
      head <= head_next;

      if (flush) begin
        // Every load without commit leaves; the tail returns to the head.
        for (int i = 0; i < N; i++) begin
          ent_state[i] <= S_FREE;
          ent_ready[i] <= 1'b0;
        end
        tail <= head_next;
      end else begin
        // Wakeup: the store a load waits for has left.
        for (int i = 0; i < N; i++)
          if (ent_wake[i]) ent_ready[i] <= 1'b1;

        // Reissue taken: the load is in flight again until it re-executes.
        if (rq_valid && rq_ready) begin
          ent_state[rq_best] <= S_RES;
          ent_ready[rq_best] <= 1'b0;
        end

        // Execution: finished, or waiting for the store that blocks it.
        if (ex_valid) begin
          ent_state[ex_i]   <= ex_done ? S_FIN : S_WAIT;
          ent_ready[ex_i]   <= !ex_done && ex_wake_now;
          ent_addr[ex_i]    <= ex_addr;
          ent_op[ex_i]      <= ex_op;
          ent_color[ex_i]   <= ex_color;
          ent_dst_tag[ex_i] <= ex_dst_tag;
          ent_age[ex_i]     <= ex_age;
          ent_wait[ex_i]    <= ex_fw_idx;
        end

        // Reservation: entries from the tail.
        for (int j = 0; j < W; j++)
          if (j < n_alloc) begin
            ent_state[idx_of(lb_ptr_add(tail, j))] <= S_RES;
            ent_ready[idx_of(lb_ptr_add(tail, j))] <= 1'b0;
          end
        tail <= lb_ptr_add(tail, n_alloc);
      end
    end
  end

endmodule
