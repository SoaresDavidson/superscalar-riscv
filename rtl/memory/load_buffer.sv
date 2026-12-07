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

    // Fields of the struct inputs, read once (Icarus: no struct field read
    // inside an always_* block).
    lsq_idx_t ex_idx;
    xlen_t    ex_addr;
    exec_op_t ex_op;
    sb_ptr_t  ex_color;
    tag_t     ex_dst_tag;
    age_t     ex_age;
    logic     ex_fw_match;
    logic     ex_fw_full;
    sb_ptr_t  ex_fw_idx;
    assign ex_idx      = ex.ld.idx;
    assign ex_addr     = ex.ld.addr;
    assign ex_op       = ex.ld.op;
    assign ex_color    = ex.ld.color;
    assign ex_dst_tag  = ex.ld.dst_tag;
    assign ex_age      = ex.ld.age;
    assign ex_fw_match = ex.fw.match;
    assign ex_fw_full  = ex.fw.full;
    assign ex_fw_idx   = ex.fw.idx;

    logic unused_ex;  // the forwarded data goes to the load pipe only
    assign unused_ex = &{1'b0, ex.fw.data};

    xlen_t    sx_addr;
    exec_op_t sx_op;
    age_t     sx_age;
    assign sx_addr = sx.addr;
    assign sx_op   = sx.op;
    assign sx_age  = sx.age;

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
    // Reservations and commits of this cycle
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
    // Selection is one AND per entry, with no comparison of ages.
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

    logic reissue_win[N];  // one-hot: the oldest entry ready for reissue
    always_comb begin
        for (int i = 0; i < N; i++) begin
            reissue_win[i] = ent_reissue[i];
            for (int j = 0; j < N; j++)
            if (j != i && ent_reissue[j] && !((i < j) ? ent_older[i][j] : !ent_older[j][i]))
                reissue_win[i] = 1'b0;
        end
    end

    // One-hot AND-OR mux of the winner's fields.
    logic                         reissue_found;
    logic [         LB_PTR_W-2:0] reissue_best;
    xlen_t                        rs_addr;
    logic [$bits(exec_op_t)-1:0]  rs_op;
    sb_ptr_t                      rs_color;
    tag_t                         rs_dst_tag;
    age_t                         rs_age;

    always_comb begin
        reissue_found = 1'b0;
        reissue_best  = '0;
        rs_addr       = '0;
        rs_op         = '0;
        rs_color      = '0;
        rs_dst_tag    = '0;
        rs_age        = '0;
        for (int i = 0; i < N; i++) begin
            reissue_found = reissue_found | reissue_win[i];
            reissue_best  = reissue_best | ({(LB_PTR_W - 1) {reissue_win[i]}} & (LB_PTR_W - 1)'(i));
            rs_addr       = rs_addr | ({XLEN{reissue_win[i]}} & ent_addr[i]);
            rs_op         = rs_op | ({$bits(exec_op_t) {reissue_win[i]}} & ent_op[i]);
            rs_color      = rs_color | ({SB_PTR_W{reissue_win[i]}} & ent_color[i]);
            rs_dst_tag    = rs_dst_tag | ({$bits(tag_t) {reissue_win[i]}} & ent_dst_tag[i]);
            rs_age        = rs_age | ({$bits(age_t) {reissue_win[i]}} & ent_age[i]);
        end
    end

    assign reissue_valid   = reissue_found && !flush;
    assign reissue.idx     = lsq_idx_t'({head[LB_PTR_W-1] ^ (int'(reissue_best) < lb_ptr_idx(head)), reissue_best});
    assign reissue.addr    = rs_addr;
    assign reissue.op      = exec_op_t'(rs_op);
    assign reissue.color   = rs_color;
    assign reissue.dst_tag = rs_dst_tag;
    assign reissue.age     = rs_age;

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
                if (reissue_valid && reissue_ready) begin
                    ent_state[reissue_best] <= S_RES;
                    ent_ready[reissue_best] <= 1'b0;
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
