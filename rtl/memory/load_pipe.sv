// Load path (wiki decision 17; spec: wiki Memory.md, "Caminho do load:
// load_pipe"). Takes one load per cycle, from the AGU or reissued by the
// load buffer, searches the store buffer, reads the data memory, builds the
// result and answers the completion on lsu_resp.
//
// E1 (combinational, the cycle the load arrives): picks the source, the older
// by age when both offer a load; drives the store buffer search; decides from
// its answer:
//   no match           read the memory      accepted with rd_ready and E2 free
//   full cover         use fw_data          accepted with E2 free
//   partial cover      the load waits       accepted at once, no read, no E2
// Only in the accept cycle: ex_valid to the load buffer and ready to the
// source. Until then the source holds the load and the search repeats, so the
// search and the read request always see the same store buffer state.
//
// E2 (a register): the accepted load waiting for its data (from the memory)
// or holding it (forwarded, or a memory answer the completion did not take
// yet). One read in flight at a time: E2 stays busy until it answers.
//
// Flush: nothing is accepted, E2 empties, and a read already accepted still
// answers (the memory ignores the flush); the drop bit discards that answer
// and holds new reads until it arrives.
module load_pipe
    import execute_pkg::*;
    import memory_pkg::*;
(
    input logic clk,
    input logic reset,
    input logic flush,

    // AGU, with a load
    input  logic     agu_valid,
    output logic     agu_ready,
    input  fu_resp_t agu_resp,     // address in result; dst_tag, age, exception
    input  exec_op_t agu_op,
    input  lsq_idx_t agu_lsq_idx,
    input  sb_ptr_t  agu_color,

    // Reissue (load buffer)
    input  logic     reissue_valid,
    output logic     reissue_ready,
    input  ld_info_t reissue,

    // Store buffer search
    output fw_req_t  fw_req,
    input  fw_resp_t fw_resp,

    // Load buffer: the load accepted this cycle and the search answer for it
    output logic   ex_valid,
    output ld_ex_t ex,

    // Data memory: read port
    output logic  rd_valid,
    input  logic  rd_ready,
    output xlen_t rd_addr,        // aligned to 8 bytes
    input  logic  rd_resp_valid,
    input  xlen_t rd_resp_data,

    // Completion
    output logic     lsu_resp_valid,
    input  logic     lsu_resp_ready,
    output fu_resp_t lsu_resp
);

    // ---------------------------------------------------------------------------
    // E1: source
    // ---------------------------------------------------------------------------
    logic unused_resp;  // fields of the AGU response the load path does not need
    assign unused_resp = &{1'b0, agu_resp.wr_en, agu_resp.cause};

    logic agu_cand;  // an AGU load that takes the path (no exception)
    logic pick_reissue;  // the reissued load goes this cycle
    assign agu_cand     = agu_valid && !agu_resp.exception;
    assign pick_reissue = reissue_valid && (!agu_cand || age_is_younger(agu_resp.age, reissue.age));

    ld_info_t agu_ld;  // the AGU's load, in the reissue's format
    assign agu_ld = '{
            idx: agu_lsq_idx,
            addr: agu_resp.result,
            op: agu_op,
            color: agu_color,
            dst_tag: agu_resp.dst_tag,
            age: agu_resp.age
        };

    // The load in E1 this cycle: the reissued one or the AGU's, whichever
    // pick_reissue chose. The rest of E1 reads only these.
    logic     e1_valid;
    ld_info_t e1;
    assign e1_valid = (agu_cand || reissue_valid) && !flush;
    assign e1       = pick_reissue ? reissue : agu_ld;

    assign fw_req   = '{addr: e1.addr, op: e1.op, color: e1.color};

    // ---------------------------------------------------------------------------
    // E2 state
    // ---------------------------------------------------------------------------
    typedef struct packed {
        logic       valid;
        logic       have;     // the data is in data (forwarded, or kept from the memory)
        xlen_t      data;     // doubleword with the bytes in place
        exec_op_t   op;
        logic [2:0] off;      // byte offset of the load in the doubleword
        tag_t       dst_tag;
        age_t       age;
    } e2_t;

    e2_t  e2;
    logic drop;  // a read accepted before a flush has not answered yet

    logic mem_ans;  // a memory answer for the load in E2
    assign mem_ans = rd_resp_valid && !drop;

    assign lsu_resp_valid = e2.valid && (e2.have || mem_ans) && !flush;

    logic e2_free;  // E2 can take a load at this edge
    assign e2_free = !e2.valid || (lsu_resp_valid && lsu_resp_ready);

    // ---------------------------------------------------------------------------
    // E1: decision and accept
    // ---------------------------------------------------------------------------
    logic partial, read_ok, accept;
    assign partial       = fw_resp.match && !fw_resp.full;
    assign read_ok       = !drop || rd_resp_valid;  // the dropped answer leaves this cycle
    assign rd_valid      = e1_valid && !fw_resp.match && e2_free && read_ok;
    assign rd_addr       = {dw_of(e1.addr), 3'b000};
    assign accept        = e1_valid && (partial || (fw_resp.full && e2_free) || (rd_valid && rd_ready));

    assign agu_ready     = (agu_valid && agu_resp.exception) || (accept && !pick_reissue);
    assign reissue_ready = accept && pick_reissue;

    assign ex_valid      = accept;
    assign ex            = '{ld: e1, fw: fw_resp};

    // ---------------------------------------------------------------------------
    // E2: response. A load to x0 has dst_tag 0, which the completion never
    // writes back, so wr_en is always 1 here.
    // ---------------------------------------------------------------------------
    xlen_t word;
    assign word = e2.have ? e2.data : rd_resp_data;

    assign lsu_resp = '{
            result: load_extract(e2.op, e2.off, word),
            dst_tag: e2.dst_tag,
            wr_en: 1'b1,
            age: e2.age,
            exception: 1'b0,
            cause: CAUSE_NONE
        };

    always_ff @(posedge clk) begin
        if (reset) begin
            e2.valid <= 1'b0;
            e2.have  <= 1'b0;
            drop     <= 1'b0;
        end else if (flush) begin
            // The read of the load in E2 has not answered: drop its answer later.
            drop     <= (drop && !rd_resp_valid) || (e2.valid && !e2.have && !rd_resp_valid);
            e2.valid <= 1'b0;
            e2.have  <= 1'b0;
        end else begin
            if (drop && rd_resp_valid) drop <= 1'b0;

            // Keep a memory answer the completion did not take.
            if (e2.valid && !e2.have && mem_ans) begin
                e2.have <= 1'b1;
                e2.data <= rd_resp_data;
            end
            if (lsu_resp_valid && lsu_resp_ready) begin
                e2.valid <= 1'b0;
                e2.have  <= 1'b0;
            end

            // A load that reads or is forwarded takes E2.
            if (accept && !partial)
                e2 <= '{
                    valid: 1'b1,
                    have: fw_resp.full,
                    data: fw_resp.data,
                    op: e1.op,
                    off: e1.addr[2:0],
                    dst_tag: e1.dst_tag,
                    age: e1.age
                };
        end
    end

endmodule
