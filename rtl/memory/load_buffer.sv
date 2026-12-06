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
    import memory_pkg::*;
#(
    parameter  int W        = 3,                       // bundle width: reservations and commits per cycle
    localparam int LB_CNT_W = $clog2(LB_ENTRIES + 1),  // 5 bits: 0..16
    localparam int N        = LB_ENTRIES               // 16
) (
    input logic clk,
    input logic reset,
    input logic flush,  // drops every load without commit

    // Dispatch
    input  logic    [       W-1:0] lb_alloc,
    output logic    [LB_CNT_W-1:0] lb_free,
    output lb_ptr_t                lb_tail,

    // Load execution (from the AGU or a reissue), with the store
    // buffer search answer for it
    input  logic     ex_valid,
    input  lsq_idx_t ex_idx,
    input  xlen_t    ex_addr,
    input  exec_op_t ex_op,
    input  sb_ptr_t  ex_color,
    input  tag_t     ex_dst_tag,
    input  age_t     ex_age,
    input  logic     ex_fw_match,
    input  logic     ex_fw_full,
    input  sb_ptr_t  ex_fw_idx,
    output logic     ex_done,      // the load finishes this cycle

    // A store left the store buffer
    input logic    ret_valid,
    input sb_ptr_t ret_idx,

    // Reissue: the oldest load ready to execute again
    output logic     reissue_valid,
    input  logic     reissue_ready,
    output lsq_idx_t reissue_idx,
    output xlen_t    reissue_addr,
    output exec_op_t reissue_op,
    output sb_ptr_t  reissue_color,
    output tag_t     reissue_dst_tag,
    output age_t     reissue_age,

    // Store execution (from the AGU) and the violation it may cause
    input  logic     sx_valid,
    input  xlen_t    sx_addr,
    input  exec_op_t sx_op,
    input  age_t     sx_age,
    output logic     viol_valid,
    output age_t     viol_age,

    // ROB
    input logic [W-1:0] ld_commit
);

    localparam logic [1:0] S_FREE = 2'd0;
    localparam logic [1:0] S_RES  = 2'd1;  // reserved, or reissued and not executed yet
    localparam logic [1:0] S_WAIT = 2'd2;  // executed, waiting for an older store to leave
    localparam logic [1:0] S_FIN  = 2'd3;  // read its data: checked for violations

    // Helpers (byte_mask, dw_of, lb_ptr_idx, lb_ptr_dist): memory_pkg.

    // ---------------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------------
    lb_ptr_t head, tail;
    logic [1:0] ent_state[N];
    logic ent_ready[N];  // waiting, and its store has left: reissue it
    xlen_t ent_addr[N];
    exec_op_t ent_op[N];
    sb_ptr_t ent_color[N];
    tag_t ent_dst_tag[N];
    age_t ent_age[N];
    sb_ptr_t ent_st_blocking_idx[N];  // store buffer index of the store a waiting load waits for

    // Counts are logic [31:0], not int unsigned: int is a 2-state type with an
    // initial value of 0, which slang passes to Yosys as an init value, and
    // Yosys then aborts on conflicting init values.
    logic [31:0] used_entries;  // reserved, waiting or finished (0..N)
    assign used_entries = lb_ptr_dist(tail, head);
    assign lb_free      = LB_CNT_W'(N - used_entries);
    assign lb_tail      = tail;

    // ---------------------------------------------------------------------------
    // Execution: the load finishes unless an older store covers only part of it
    // ---------------------------------------------------------------------------
    assign ex_done      = !(ex_fw_match && !ex_fw_full);

    // A load that decides to wait in the cycle its store leaves would wait for
    // a store that never leaves again: it is ready for reissue at once (the
    // memory read of this cycle does not see that store's write).
    logic ex_wake_now;
    assign ex_wake_now = ret_valid && (ex_fw_idx == ret_idx);

    // ---------------------------------------------------------------------------
    // Per-entry views, by genvar (Icarus: no variable index followed by a
    // second select)
    // ---------------------------------------------------------------------------
    logic [     7:0] st_mask;
    logic [XLEN-4:0] st_dw;  // doubleword number (address >> 3), as in store_buffer
    assign st_mask = byte_mask(sx_addr, sx_op);
    assign st_dw   = dw_of(sx_addr);

    logic ent_viol[N];  // a finished load younger than the store overlaps it
    logic ent_wake[N];  // a waiting load whose store leaves now
    logic ent_reissue  [N];  // ready for reissue

    for (genvar i = 0; i < N; i++) begin : g_view
        logic [     7:0] m;
        logic [XLEN-4:0] dw;
        assign m = byte_mask(ent_addr[i], ent_op[i]);
        assign dw = dw_of(ent_addr[i]);
        assign ent_viol[i] = (ent_state[i] == S_FIN) && age_is_younger(
            ent_age[i], sx_age
        ) && (dw == st_dw) && ((m & st_mask) != '0);
        assign ent_wake[i] = (ent_state[i] == S_WAIT) && ret_valid && (ent_st_blocking_idx[i] == ret_idx);
        assign ent_reissue[i] = (ent_state[i] == S_WAIT) && ent_ready[i];
    end

    // ---------------------------------------------------------------------------
    // Violation: an older store executes after a younger load read. The load
    // finishing in this same cycle is checked too: neither search sees the other.
    // ---------------------------------------------------------------------------
    logic ex_viol;
    logic [XLEN-4:0] ex_dw;
    assign ex_dw = dw_of(ex_addr);
    assign ex_viol = ex_valid && ex_done && age_is_younger(
        ex_age, sx_age
    ) && (ex_dw == st_dw) && ((byte_mask(
        ex_addr, ex_op
    ) & st_mask) != '0);

    logic any_viol;
    always_comb begin
        any_viol = ex_viol;
        for (int i = 0; i < N; i++) if (ent_viol[i]) any_viol = 1'b1;
    end

    assign viol_valid = sx_valid && !flush && any_viol;
    assign viol_age   = sx_age;

    // ---------------------------------------------------------------------------
    // Reissue, chosen one cycle ahead. The search for the oldest ready load is
    // a serial loop over every entry, too long to feed the outputs and the
    // load pipe's E1 in the same cycle, so its result goes to a register
    // (rs_valid, rs_idx) and the outputs come from that register:
    //   - the offer is re-checked against the current state of the entry
    //     (ent_reissue[rs_idx]): an entry that left, was flushed or was taken
    //     since the choice is not offered;
    //   - the payload is read from the entry now, never kept from the choice;
    //   - the search skips the registered entry, so the one accepted this
    //     cycle is never chosen again for the next one;
    //   - an offer still valid and not taken is kept (it may not be the oldest
    //     any more; the load pipe still compares its age with the AGU's load).
    // A load becomes visible to reissue one cycle after it is ready.
    // ---------------------------------------------------------------------------
    logic                reissue_found;
    logic [LB_PTR_W-2:0] reissue_best;
    logic                rs_valid;  // registered choice
    logic [LB_PTR_W-2:0] rs_idx;
    logic                rs_ok;     // the registered entry is still ready for reissue
    logic                rs_take;   // the registered offer is accepted this cycle

    logic ent_cand[N];  // ready for reissue and not the registered entry
    for (genvar i = 0; i < N; i++) begin : g_cand
        assign ent_cand[i] = ent_reissue[i] && !(rs_valid && (rs_idx == (LB_PTR_W - 1)'(i)));
    end

    // The oldest candidate (no break: an entry replaces the best so far when
    // the best is younger than it).
    always_comb begin
        reissue_found = 1'b0;
        reissue_best  = '0;
        for (int i = 0; i < N; i++)
        if (ent_cand[i] && (!reissue_found || age_is_younger(ent_age[reissue_best], ent_age[i]))) begin
            reissue_found = 1'b1;
            reissue_best  = (LB_PTR_W - 1)'(i);
        end
    end

    assign rs_ok   = rs_valid && ent_reissue[rs_idx];
    assign rs_take = reissue_valid && reissue_ready;

    always_ff @(posedge clk) begin
        if (reset || flush) begin
            rs_valid <= 1'b0;
            rs_idx   <= '0;
        end else if (rs_take || !rs_ok) begin
            rs_valid <= reissue_found;
            rs_idx   <= reissue_best;
        end
    end

    assign reissue_valid   = rs_ok && !flush;
    assign reissue_idx     = lsq_idx_t'({head[LB_PTR_W-1] ^ (rs_idx < (LB_PTR_W - 1)'(lb_ptr_idx(head))), rs_idx});
    assign reissue_addr    = ent_addr[rs_idx];
    assign reissue_op      = exec_op_t'(ent_op[rs_idx]);
    assign reissue_color   = ent_color[rs_idx];
    assign reissue_dst_tag = ent_dst_tag[rs_idx];
    assign reissue_age     = ent_age[rs_idx];

    // ---------------------------------------------------------------------------
    // Update
    // ---------------------------------------------------------------------------
    logic [31:0] n_alloc, n_commit;
    always_comb begin
        n_alloc  = 0;
        n_commit = 0;
        for (int k = 0; k < W; k++) begin
            n_alloc  = n_alloc + 32'(lb_alloc[k]);
            n_commit = n_commit + 32'(ld_commit[k]);
        end
    end

    lb_ptr_t head_next;
    assign head_next = lb_ptr_add(head, n_commit);

    // Entries written by the always_ff below. Computed here, not inside it: a
    // function call in the index of a nonblocking write makes version 5.032 of
    // the linter abort with an internal error (V3Delayed, "Multiple Write refs
    // on LHS of NBA").
    logic [LB_PTR_W-2:0] ex_i;  // entry of the executing load
    logic [LB_PTR_W-2:0] commit_i[W];  // entry freed by commit slot g
    logic [LB_PTR_W-2:0] alloc_i [W];  // entry reserved by bundle slot g
    assign ex_i = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_t'(ex_idx)));
    for (genvar g = 0; g < W; g++) begin : g_slot_i
        assign commit_i[g] = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_add(head, g)));
        assign alloc_i[g]  = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_add(tail, g)));
    end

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
            for (int j = 0; j < W; j++) if (j < n_commit) ent_state[commit_i[j]] <= S_FREE;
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
                for (int i = 0; i < N; i++) if (ent_wake[i]) ent_ready[i] <= 1'b1;

                // Reissue taken: the load is in flight again until it re-executes.
                if (rs_take) begin
                    ent_state[rs_idx] <= S_RES;
                    ent_ready[rs_idx] <= 1'b0;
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
                    ent_st_blocking_idx[ex_i] <= ex_fw_idx;
                end

                // Reservation: entries from the tail.
                for (int j = 0; j < W; j++)
                if (j < n_alloc) begin
                    ent_state[alloc_i[j]] <= S_RES;
                    ent_ready[alloc_i[j]] <= 1'b0;
                end
                tail <= lb_ptr_add(tail, n_alloc);
            end
        end
    end

endmodule
