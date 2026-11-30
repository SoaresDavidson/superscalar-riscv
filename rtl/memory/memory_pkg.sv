// Helpers shared by the Memory blocks (store_buffer, load_buffer). Types and
// sizes (sb_ptr_t, lb_ptr_t, SB_ENTRIES, LB_ENTRIES, sb_ptr_add, lb_ptr_add)
// live in execute_pkg; this package holds only the functions both buffers use.
//
// Pointers are an index counted modulo *_ENTRIES plus a wrap bit. SystemVerilog
// has no function generic over a type, so each pointer type has its own
// version, written once here.
//
// The helpers take a whole pointer or address and use only part of it: the
// selects stay inside functions (Icarus: no variable index followed by a
// second select in an always_* block).
/* verilator lint_off UNUSEDSIGNAL */
package memory_pkg;
  import execute_pkg::*;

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
    return (sb_ptr_ord(a) + 2 * SB_ENTRIES - sb_ptr_ord(b)) % (2 * SB_ENTRIES);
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
    return (lb_ptr_ord(a) + 2 * LB_ENTRIES - lb_ptr_ord(b)) % (2 * LB_ENTRIES);
  endfunction

endpackage
/* verilator lint_on UNUSEDSIGNAL */
