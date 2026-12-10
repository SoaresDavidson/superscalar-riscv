// Types and helpers shared by the Memory blocks (store_buffer, load_buffer,
// load_pipe, data_mem). The base types and sizes (sb_ptr_t, lb_ptr_t,
// SB_ENTRIES, LB_ENTRIES, sb_ptr_add, lb_ptr_add) live in execute_pkg; this
// package holds the payloads that travel between the Memory blocks and the
// functions the buffers use.
//
// Pointers are an index counted modulo *_ENTRIES plus a wrap bit. SystemVerilog
// has no function generic over a type, so each pointer type has its own
// version, written once here.
/* verilator lint_off UNUSEDSIGNAL */
package memory_pkg;
  import execute_pkg::*;

  // ---------------------------------------------------------------------
  // Payloads between the blocks. valid/ready travel as separate ports.
  // ---------------------------------------------------------------------
  // A load: the load buffer's reissue (load_buffer -> load_pipe) and the
  // load part of an execution (ld_ex_t).
  typedef struct packed {
    lsq_idx_t idx;
    xlen_t    addr;
    exec_op_t op;
    sb_ptr_t  color;
    tag_t     dst_tag;
    age_t     age;
  } ld_info_t;

  // Forwarding search, load_pipe -> store_buffer.
  typedef struct packed {
    xlen_t    addr;
    exec_op_t op;
    sb_ptr_t  color;
  } fw_req_t;

  // Its answer, store_buffer -> load_pipe (combinational).
  typedef struct packed {
    logic    match;   // an older store of the same color touches the bytes
    logic    full;    // and it covers every byte of the load
    xlen_t   data;    // doubleword with the bytes in place
    sb_ptr_t idx;     // the youngest such store
  } fw_resp_t;

  // A load accepted by the load_pipe, with the search answer for it
  // (load_pipe -> load_buffer). The load buffer does not read fw.data.
  typedef struct packed {
    ld_info_t ld;
    fw_resp_t fw;
  } ld_ex_t;

  // A store that left the AGU, for the violation check (core -> load_buffer).
  typedef struct packed {
    xlen_t    addr;
    exec_op_t op;
    age_t     age;
  } st_chk_t;

  // Data memory write, store_buffer -> data_mem.
  typedef struct packed {
    xlen_t      addr;   // aligned to 8 bytes
    xlen_t      data;   // bytes already in place
    logic [7:0] strb;
  } dmem_wr_t;

  // ---------------------------------------------------------------------
  // Accesses
  // ---------------------------------------------------------------------
  // Bytes of the doubleword that an access touches.
  function automatic logic [7:0] byte_mask(input xlen_t a, input exec_op_t op);
    logic [7:0] m;
    case (op)
      AGU_LB, AGU_LBU, AGU_SB: m = 8'b0000_0001;
      AGU_LH, AGU_LHU, AGU_SH: m = 8'b0000_0011;
      AGU_LW, AGU_LWU, AGU_SW: m = 8'b0000_1111;
      default:                 m = 8'b1111_1111;
    endcase
    return m << a[2:0];
  endfunction

  // The data moved to the bytes it takes in the doubleword.
  function automatic xlen_t lane(input xlen_t a, input xlen_t d);
    return d << {a[2:0], 3'b000};
  endfunction

  // Doubleword number: the address without its 3 low bits (the byte in the
  // word). Not the byte address with the low bits zeroed: both name the same
  // word, and the number is 3 bits narrower, so the comparators are smaller.
  function automatic logic [XLEN-4:0] dw_of(input xlen_t a);
    return a[XLEN-1:3];
  endfunction

  // A load's result from the doubleword it reads (memory word or forwarded
  // data, both with the bytes in place): shift the bytes down by the offset,
  // keep the access size, then sign- or zero-extend to XLEN.
  function automatic xlen_t load_extract(input exec_op_t op, input logic [2:0] off,
                                         input xlen_t word);
    xlen_t s;
    s = word >> {off, 3'b000};
    case (op)
      AGU_LB:  return {{(XLEN-8){s[7]}},   s[7:0]};
      AGU_LBU: return {{(XLEN-8){1'b0}},   s[7:0]};
      AGU_LH:  return {{(XLEN-16){s[15]}}, s[15:0]};
      AGU_LHU: return {{(XLEN-16){1'b0}},  s[15:0]};
      AGU_LW:  return {{(XLEN-32){s[31]}}, s[31:0]};
      AGU_LWU: return {{(XLEN-32){1'b0}},  s[31:0]};
      default: return s;   // AGU_LD
    endcase
  endfunction

  // ---------------------------------------------------------------------
  // (a - b) mod m, for a and b below m: a - b, plus m when that goes below
  // zero. Not written as %: with int operands Yosys cannot tell they stay
  // below m, and a % by an m that is not a power of 2 (the store buffer has
  // 12 entries) became a 32-bit divider, one per call. m is at most
  // 2 * *_ENTRIES, which fits in LSQ_IDX_W bits; d has one bit more for the
  // borrow. Both forms give the same result whenever a, b < m.
  // ---------------------------------------------------------------------
  function automatic int unsigned sub_mod(input int unsigned a, input int unsigned b,
                                          input int unsigned m);
    logic [LSQ_IDX_W:0] d;
    d = (LSQ_IDX_W + 1)'(a) - (LSQ_IDX_W + 1)'(b);
    if (d[LSQ_IDX_W]) d = d + (LSQ_IDX_W + 1)'(m);
    return int'(d);
  endfunction

  // ---------------------------------------------------------------------
  // Store buffer pointers
  // ---------------------------------------------------------------------
  // Entry index, without the wrap bit.
  function automatic int unsigned sb_ptr_idx(input sb_ptr_t p);
    return int'(p[SB_PTR_W-2:0]);
  endfunction

  // Position on the 2N circle: index, plus N on odd laps.
  function automatic int unsigned sb_ptr_ord(input sb_ptr_t p);
    return sb_ptr_idx(p) + (p[SB_PTR_W-1] ? SB_ENTRIES : 0);
  endfunction

  // How far a is after b, in entries (0..2N-1).
  function automatic int unsigned sb_ptr_dist(input sb_ptr_t a, input sb_ptr_t b);
    return sub_mod(sb_ptr_ord(a), sb_ptr_ord(b), 2 * SB_ENTRIES);
  endfunction

  // ---------------------------------------------------------------------
  // Load buffer pointers
  // ---------------------------------------------------------------------
  function automatic int unsigned lb_ptr_idx(input lb_ptr_t p);
    return int'(p[LB_PTR_W-2:0]);
  endfunction

  function automatic int unsigned lb_ptr_ord(input lb_ptr_t p);
    return lb_ptr_idx(p) + (p[LB_PTR_W-1] ? LB_ENTRIES : 0);
  endfunction

  function automatic int unsigned lb_ptr_dist(input lb_ptr_t a, input lb_ptr_t b);
    return sub_mod(lb_ptr_ord(a), lb_ptr_ord(b), 2 * LB_ENTRIES);
  endfunction

endpackage
/* verilator lint_on UNUSEDSIGNAL */
