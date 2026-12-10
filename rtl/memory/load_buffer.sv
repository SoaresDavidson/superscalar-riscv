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
// ent[i] is load buffer entry i; an ent_ array (ent_viol, ent_wake, ...) is a
// per-entry view computed from it.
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
    input  ld_ex_t   ex,
    output logic     ex_done,      // the load finishes this cycle

    // A store left the store buffer
    input logic    ret_valid,
    input sb_ptr_t ret_idx,

    // Reissue: the oldest load ready to execute again
    output logic     reissue_valid,
    input  logic     reissue_ready,
    output ld_info_t reissue,

    // Store execution (from the AGU) and the violation it may cause
    input  logic     sx_valid,
    input  st_chk_t  sx,
    output logic     viol_valid,
    output age_t     viol_age,

    // ROB
    input logic [W-1:0] ld_commit
);

    logic unused_ex;  // the forwarded data goes to the load pipe only
    assign unused_ex = &{1'b0, ex.fw.data};

    typedef enum logic [1:0] {
        S_FREE,
        S_RES,   // reserved, or reissued and not executed yet
        S_WAIT,  // executed, waiting for an older store to leave
        S_FIN    // read its data: checked for violations
    } state_t;

    // Helpers (byte_mask, dw_of, lb_ptr_idx, lb_ptr_dist): memory_pkg.

    // ---------------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------------
    // One entry. The reset clears only state and ready.
    typedef struct packed {
        state_t   state;
        logic     ready;            // waiting, and its store has left: reissue it
        // The load as it executed. Its idx is the entry's own pointer, wrap
        // bit included, which does not change while the entry is in use: the
        // reissue hands it back as is.
        ld_info_t ld;
        sb_ptr_t  st_blocking_idx;  // store buffer index of the store a waiting load waits for
    } lb_ent_t;

    lb_ptr_t head, tail;
    lb_ent_t ent[N];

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
    assign ex_done      = !(ex.fw.match && !ex.fw.full);

    // A load that decides to wait in the cycle its store leaves would wait for
    // a store that never leaves again: it is ready for reissue at once (the
    // memory read of this cycle does not see that store's write).
    logic ex_wake_now;
    assign ex_wake_now = ret_valid && (ex.fw.idx == ret_idx);

    // ---------------------------------------------------------------------------
    // Violation: an older store executes after a younger load read. The load
    // finishing in this same cycle is checked too: neither search sees the other.
    // ---------------------------------------------------------------------------
    // Load ld overlaps the store sx: younger, same doubleword, a common byte.
    // It reads only the address, op and age of the load.
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic hits_store(input ld_info_t ld);
        return age_is_younger(ld.age, sx.age) && (dw_of(ld.addr) == dw_of(sx.addr)) &&
               ((byte_mask(ld.addr, ld.op) & byte_mask(sx.addr, sx.op)) != '0);
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    logic [N-1:0] ent_viol;     // a finished load younger than the store overlaps it
    logic [N-1:0] ent_wake;     // a waiting load whose store leaves now
    logic [N-1:0] ent_reissue;  // ready for reissue

    always_comb begin
        for (int i = 0; i < N; i++) begin
            ent_viol[i]    = (ent[i].state == S_FIN) && hits_store(ent[i].ld);
            ent_wake[i]    = (ent[i].state == S_WAIT) && ret_valid &&
                             (ent[i].st_blocking_idx == ret_idx);
            ent_reissue[i] = (ent[i].state == S_WAIT) && ent[i].ready;
        end
    end

    logic ex_viol;
    assign ex_viol = ex_valid && ex_done && hits_store(ex.ld);

    assign viol_valid = sx_valid && !flush && (ex_viol || |ent_viol);
    assign viol_age   = sx.age;

    // ---------------------------------------------------------------------------
    // Reservations and commits of this cycle
    // ---------------------------------------------------------------------------
    logic [31:0] n_alloc, n_commit;
    assign n_alloc  = 32'($countones(lb_alloc));
    assign n_commit = 32'($countones(ld_commit));

    // ---------------------------------------------------------------------------
    // Reissue: the oldest ready load, picked with an age matrix.
    //
    // Entries are reserved in program order, so the oldest ready load is the one
    // reserved first; ent_age (written later, at execution) is not needed to
    // pick it. ent_older holds, for every pair i < j, "entry i is older than
    // entry j" (entry j is older than entry i when it is 0): N*(N-1)/2 bits,
    // kept at ent_older[i][j]. A reservation writes every bit of its
    // entry: older than nothing already in the buffer, and among the entries
    // reserved in the same cycle, the lower slot is older. Commit and flush
    // leave the bits alone: a free entry's bits are stale, never read by the
    // selection (ent_reissue masks them), and rewritten when it is reserved.
    // Selection reads the full matrix, older[i][j] for every pair, and the
    // winner's load leaves through a one-hot AND-OR of whole ld_info_t entries:
    // one AND per entry, no comparison of ages, no index to rebuild.
    // ---------------------------------------------------------------------------
    localparam int SLOT_W = $clog2(W) + 1;

    logic ent_older[N][N];  // only [i][j] with i < j is used

    logic [LB_PTR_W-2:0] slot_ent[W];  // entry each bundle slot would reserve
    for (genvar s = 0; s < W; s++) begin : g_slot
        assign slot_ent[s] = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_add(tail, s)));
    end

    logic ent_res_now[N];  // reserved this cycle
    logic [SLOT_W-1:0] ent_res_slot[N];  // its slot in the bundle

    always_comb begin
        for (int e = 0; e < N; e++) begin
            ent_res_now[e]  = 1'b0;
            ent_res_slot[e] = '0;
        end
        for (int s = 0; s < W; s++)
        if (!flush && (s < n_alloc)) begin
            ent_res_now[slot_ent[s]]  = 1'b1;
            ent_res_slot[slot_ent[s]] = SLOT_W'(s);
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++) if (i < j) ent_older[i][j] <= 1'b0;
        end else begin
            for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++)
            if (i >= j) begin
                // unused: the pair is kept once, at [min][max]
            end else if (ent_res_now[j] && (!ent_res_now[i] || ent_res_slot[i] < ent_res_slot[j]))
                ent_older[i][j] <= 1'b1;  // j is the younger one
            else if (ent_res_now[i]) ent_older[i][j] <= 1'b0;  // i is the younger one
        end
    end

    // Full view of the matrix: older[i][j] = "entry i is older than entry j".
    logic older[N][N];
    always_comb begin
        for (int i = 0; i < N; i++)
        for (int j = 0; j < N; j++)
            older[i][j] = (i < j) ? ent_older[i][j] : (i > j) ? !ent_older[j][i] : 1'b0;
    end

    // The oldest ready entry: ready, and older than every other ready entry.
    logic [N-1:0] reissue_win;  // one-hot
    always_comb begin
        for (int i = 0; i < N; i++) begin
            reissue_win[i] = ent_reissue[i];
            for (int j = 0; j < N; j++)
            if (j != i && ent_reissue[j] && !older[i][j]) reissue_win[i] = 1'b0;
        end
    end

    // One-hot AND-OR mux of the winner's whole entry.
    always_comb begin
        reissue = '0;
        for (int i = 0; i < N; i++)
            reissue = reissue | ({$bits(ld_info_t){reissue_win[i]}} & ent[i].ld);
    end

    assign reissue_valid = |reissue_win && !flush;

    // ---------------------------------------------------------------------------
    // Update
    // ---------------------------------------------------------------------------
    lb_ptr_t head_next;
    assign head_next = lb_ptr_add(head, n_commit);

    // Entries written by the always_ff below. Computed here, not inside it: a
    // function call in the index of a nonblocking write makes version 5.032 of
    // the linter abort with an internal error (V3Delayed, "Multiple Write refs
    // on LHS of NBA").
    logic [LB_PTR_W-2:0] ex_i;  // entry of the executing load
    logic [LB_PTR_W-2:0] commit_i[W];  // entry freed by commit slot g
    logic [LB_PTR_W-2:0] alloc_i [W];  // entry reserved by bundle slot g
    assign ex_i = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_t'(ex.ld.idx)));
    for (genvar g = 0; g < W; g++) begin : g_slot_i
        assign commit_i[g] = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_add(head, g)));
        assign alloc_i[g]  = (LB_PTR_W - 1)'(lb_ptr_idx(lb_ptr_add(tail, g)));
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            head <= '0;
            tail <= '0;
            for (int i = 0; i < N; i++) begin
                ent[i].state <= S_FREE;
                ent[i].ready <= 1'b0;
            end
        end else begin
            // Commit: the oldest loads leave.
            for (int j = 0; j < W; j++) if (j < n_commit) ent[commit_i[j]].state <= S_FREE;
            head <= head_next;

            if (flush) begin
                // Every load without commit leaves; the tail returns to the head.
                for (int i = 0; i < N; i++) begin
                    ent[i].state <= S_FREE;
                    ent[i].ready <= 1'b0;
                end
                tail <= head_next;
            end else begin
                // Wakeup: the store a load waits for has left.
                for (int i = 0; i < N; i++) if (ent_wake[i]) ent[i].ready <= 1'b1;

                // Reissue taken: the load is in flight again until it re-executes.
                if (reissue_valid && reissue_ready)
                    for (int i = 0; i < N; i++)
                    if (reissue_win[i]) begin
                        ent[i].state <= S_RES;
                        ent[i].ready <= 1'b0;
                    end

                // Execution: finished, or waiting for the store that blocks it.
                if (ex_valid) begin
                    ent[ex_i] <= '{state:           ex_done ? S_FIN : S_WAIT,
                                   ready:           !ex_done && ex_wake_now,
                                   ld:              ex.ld,
                                   st_blocking_idx: ex.fw.idx};
                end

                // Reservation: entries from the tail.
                for (int j = 0; j < W; j++)
                if (j < n_alloc) begin
                    ent[alloc_i[j]].state <= S_RES;
                    ent[alloc_i[j]].ready <= 1'b0;
                end
                tail <= lb_ptr_add(tail, n_alloc);
            end
        end
    end

endmodule
