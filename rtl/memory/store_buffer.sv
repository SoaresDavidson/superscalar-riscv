// Store buffer (wiki decision 17). Holds the stores that have not written
// memory yet, in program order: reserved at dispatch, filled when the store
// AGU executes (finished), committed by the ROB (completed) and written to the
// data memory from the head, one per cycle (retired).
// Spec: wiki Memory.md, "Store buffer: interface do bloco" and "Ciclo de vida
// de uma entrada".
//
// Three pointers, each an index counted modulo SB_ENTRIES plus a wrap bit
// (sb_ptr_t, execute_pkg): tail (next entry to reserve), commit_ptr (first
// entry not committed) and head (next entry to write). Valid entries go from
// head to tail - 1; the completed ones from head to commit_ptr - 1.
//
// The commit only moves commit_ptr: the write to memory happens later, from
// the head, when the data memory takes it. The retire_team commits at most one store
// per cycle; the buffer counts the bits of st_commit anyway.
//
// The forwarding search is combinational: among the finished and completed
// entries from the head up to the load's color, the youngest that overlaps
// the load. A reserved entry has no address yet and is skipped (the load
// speculates; the load buffer checks later).
module store_buffer
    import execute_pkg::*;
    import memory_pkg::*;
#(
    parameter  int W        = 3,                       // bundle width: reservations and commits per cycle
    localparam int SB_CNT_W = $clog2(SB_ENTRIES + 1),
    localparam int N        = SB_ENTRIES
) (
    input logic clk,
    input logic reset,
    input logic flush,  // drops what is not completed

    // Dispatch
    input  logic    [       W-1:0] sb_alloc,
    output logic    [SB_CNT_W-1:0] sb_free,
    output sb_ptr_t                sb_tail,

    // AGU, with a store
    input logic     st_valid,
    input fu_resp_t st_resp,   // address in result; exception
    input xlen_t    st_data,
    input exec_op_t st_op,
    input lsq_idx_t st_idx,

    // ROB
    input  logic [W-1:0] st_commit,
    output logic         lsu_ready,

    // Data memory: write port
    output logic     wr_valid,
    input  logic     wr_ready,
    output dmem_wr_t wr,

    // A store left the buffer (for the load buffer)
    output logic    ret_valid,
    output sb_ptr_t ret_idx,

    // Forwarding search (from the load side)
    input  fw_req_t  fw_req,
    output fw_resp_t fw_resp,

    output logic sb_empty
);

    typedef enum logic [1:0] {
        S_FREE,
        S_RES,   // reserved: no address or data yet
        S_FIN,   // finished: address and data, speculative
        S_COMP   // completed: committed, waiting to write
    } state_t;

    // One entry. The reset clears only state. The AGU writes the other fields
    // already in the form the search and the memory write use, so the shift
    // and the mask decode happen once, at the write port, not once per entry.
    //
    // dw is the doubleword number (address >> 3), not the byte address with
    // the low 3 bits zeroed: both name the same 8-byte word, and the number is
    // 3 bits narrower, so every comparator in the search is smaller. Accesses
    // are aligned (decision 8), so none spans two doublewords, and two accesses
    // can overlap only if their doubleword numbers are equal. The low 3 bits
    // live on in mask and lane.
    typedef struct packed {
        state_t          state;
        logic [XLEN-4:0] dw;    // doubleword number
        logic [7:0]      mask;  // bytes of the doubleword the store writes
        xlen_t           lane;  // the data moved to those bytes
    } sb_ent_t;

    // Helpers (byte_mask, lane, dw_of, sb_ptr_idx, sb_ptr_dist, sub_mod): memory_pkg.

    // ---------------------------------------------------------------------------
    // State. ent[i] is store buffer entry i; an ent_ array (ent_vis,
    // ent_dist) is a per-entry view computed from it.
    // ---------------------------------------------------------------------------
    sb_ptr_t head, commit_ptr, tail;
    sb_ent_t ent[N];

    // Per-entry views for the search.
    logic        ent_vis [N];  // finished or completed: visible to loads
    logic [31:0] ent_dist[N];  // entries after the head

    always_comb begin
        for (int i = 0; i < N; i++) begin
            ent_vis[i]  = ent[i].state inside {S_FIN, S_COMP};
            ent_dist[i] = sub_mod(i, sb_ptr_idx(head), N);
        end
    end

    // Counts and distances are logic [31:0], not int unsigned: int is a 2-state
    // type with an initial value of 0, which slang passes to Yosys as an init
    // value, and Yosys then aborts on conflicting init values.
    logic [31:0] used_entries;  // reserved, finished or completed (0..N)
    assign used_entries = sb_ptr_dist(tail, head);
    assign sb_free      = SB_CNT_W'(N - used_entries);
    assign sb_tail      = tail;
    assign sb_empty     = (used_entries == 0);
    assign lsu_ready    = 1'b1;

    // ---------------------------------------------------------------------------
    // Write to memory: the completed entry at the head
    // ---------------------------------------------------------------------------
    logic [SB_PTR_W-2:0] hd;  // index of the head entry
    assign hd = (SB_PTR_W - 1)'(sb_ptr_idx(head));

    // The head entry, picked by a loop over constant indices. Reading
    // ent[hd] (or ent[best] below) with a variable index makes Yosys infer ent
    // as a memory with one row per index value: 16 rows for a 4-bit index,
    // four of them flops that no write reaches.
    sb_ent_t hd_ent;
    always_comb begin
        hd_ent = '0;
        for (int i = 0; i < N; i++) if (hd == (SB_PTR_W - 1)'(i)) hd_ent = ent[i];
    end

    // Entries written by the always_ff below. Computed here, not inside it: a
    // function call in the index of a nonblocking write makes version 5.032 of
    // the linter abort with an internal error (V3Delayed, "Multiple Write refs
    // on LHS of NBA").
    logic [SB_PTR_W-2:0] st_i;  // entry the AGU fills
    logic [SB_PTR_W-2:0] alloc_i                      [W];  // entry reserved by bundle slot g
    assign st_i = (SB_PTR_W - 1)'(sb_ptr_idx(sb_ptr_t'(st_idx)));
    for (genvar g = 0; g < W; g++) begin : g_alloc_i
        assign alloc_i[g] = (SB_PTR_W - 1)'(sb_ptr_idx(sb_ptr_add(tail, g)));
    end

    assign wr_valid  = (commit_ptr != head);
    assign wr        = '{
            addr: {hd_ent.dw, 3'b000},  // back to a byte address
            data: hd_ent.lane,
            strb: hd_ent.mask
        };
    assign ret_valid = wr_valid && wr_ready;
    assign ret_idx   = head;

    // ---------------------------------------------------------------------------
    // Forwarding search
    // ---------------------------------------------------------------------------
    logic [     7:0] ld_mask;
    logic [XLEN-4:0] ld_dw;
    logic [    31:0] color_d;
    logic            color_ok;  // the color points to an entry still in the buffer

    assign ld_mask  = byte_mask(fw_req.addr, fw_req.op);
    assign ld_dw    = dw_of(fw_req.addr);   // doubleword number of the load, as ent[i].dw
    assign color_d  = sb_ptr_dist(fw_req.color, head);
    assign color_ok = color_d < used_entries;

    // Every entry is tested at once (hit), and the youngest hit is chosen
    // without walking the entries in order: entry i wins when no other hit is
    // younger. Whether entry j is younger than entry i depends only on the
    // head, not on the load, so the choice costs one AND per pair and the
    // answer leaves through an AND-OR mux. A loop that kept the best entry so
    // far, comparing each entry against it, chained N comparators and muxes
    // in series and was the critical path of the block.
    logic [N-1:0] hit;              // an older, visible store that overlaps the load
    logic [N-1:0] younger_hit[N];   // younger_hit[i][j]: entry j hits and is younger than i
    logic [N-1:0] pick;             // the youngest hit (one-hot, or zero)

    always_comb begin
        for (int i = 0; i < N; i++)
            hit[i] = color_ok && ent_vis[i] && ent_dist[i] <= color_d && ent[i].dw == ld_dw &&
                     (ent[i].mask & ld_mask) != '0;
        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) younger_hit[i][j] = hit[j] && ent_dist[j] > ent_dist[i];
            pick[i] = hit[i] && younger_hit[i] == '0;
        end
    end

    logic        found;
    logic [ 7:0] best_mask;  // the store found: its bytes,
    xlen_t       best_lane;  // its data
    logic [31:0] best_d;     // and its distance from the head

    always_comb begin
        found     = |hit;
        best_mask = '0;
        best_lane = '0;
        best_d    = 0;
        for (int i = 0; i < N; i++) begin
            best_mask |= pick[i] ? ent[i].mask : '0;
            best_lane |= pick[i] ? ent[i].lane : '0;
            best_d    |= pick[i] ? ent_dist[i] : '0;
        end
    end

    logic unused_pick;  // fields of the head entry the write does not need
    assign unused_pick = &{1'b0, hd_ent.state};

    assign fw_resp = '{
            match: found,
            full: found && ((ld_mask & ~best_mask) == '0),
            data: best_lane,
            idx: sb_ptr_add(head, best_d)
        };

    // ---------------------------------------------------------------------------
    // Update
    // ---------------------------------------------------------------------------
    logic [31:0] n_alloc, n_commit;
    assign n_alloc  = 32'($countones(sb_alloc));
    assign n_commit = 32'($countones(st_commit));

    // Entries committed in this cycle: they survive a flush of the same cycle.
    logic committing[N];
    for (genvar i = 0; i < N; i++) begin : g_cm
        assign committing[i] = sub_mod(i, sb_ptr_idx(commit_ptr), N) < n_commit;
    end

    logic unused_resp;  // fields of the store's response the buffer does not need
    assign unused_resp = &{1'b0, st_resp.dst_tag, st_resp.wr_en, st_resp.age, st_resp.cause};

    sb_ptr_t commit_ptr_next;
    assign commit_ptr_next = sb_ptr_add(commit_ptr, n_commit);

    always_ff @(posedge clk) begin
        if (reset) begin
            head       <= '0;
            commit_ptr <= '0;
            tail       <= '0;
            for (int i = 0; i < N; i++) ent[i].state <= S_FREE;
        end else begin
            // Retire: the head entry was written.
            if (ret_valid) begin
                ent[hd].state <= S_FREE;
                head <= sb_ptr_add(head, 1);
            end

            // Commit: finished -> completed.
            for (int i = 0; i < N; i++) if (committing[i]) ent[i].state <= S_COMP;
            commit_ptr <= commit_ptr_next;

            if (flush) begin
                // Everything not completed goes back to free; the tail returns to
                // the completed boundary, after this cycle's commit.
                for (int i = 0; i < N; i++)
                if (!committing[i] && ent[i].state inside {S_RES, S_FIN}) ent[i].state <= S_FREE;
                tail <= commit_ptr_next;
            end else begin
                // Execution: the AGU fills the store's reserved entry.
                if (st_valid && !st_resp.exception) begin
                    ent[st_i] <= '{
                        state: S_FIN,
                        dw: dw_of(st_resp.result),
                        mask: byte_mask(st_resp.result, st_op),
                        lane: lane(st_resp.result, st_data)
                    };
                end
                // Reservation: entries from the tail.
                for (int j = 0; j < W; j++) if (j < n_alloc) ent[alloc_i[j]].state <= S_RES;
                tail <= sb_ptr_add(tail, n_alloc);
            end
        end
    end

endmodule
