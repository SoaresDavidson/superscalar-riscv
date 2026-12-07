// Data memory, simulation model (wiki decision 17; spec: wiki Memory.md,
// "Memória de dados síncrona"). One read port and one write port (1R1W),
// 64-bit words, little-endian, byte enables on the write.
//
// The read is synchronous: a read accepted at an edge (rd_valid && rd_ready)
// answers LAT cycles later on rd_resp_valid / rd_resp_data, in order, with no
// ready (the requester keeps the answer). The word is read at the accepting
// edge, so a write accepted at an earlier edge is visible and one accepted at
// the same edge is not.
//
// A read and a write to the same doubleword in the same cycle: the write waits
// (wr_ready = 0) and the read goes. The SRAM macro behind data_mem_sram gives
// an undefined word in that case; this model follows the same rule so both
// behave alike.
//
// STALL_PCT > 0 drops rd_ready at random in that share of the cycles, to test
// that the requester does not count on a fixed timing. data_mem_sram
// (rtl/memory/sky130/) has the same ports over the sky130 macros, for
// synthesis.
module data_mem
  import execute_pkg::*;
  import memory_pkg::*;
#(
    parameter int    LAT       = 1,     // read latency in cycles, >= 1
    parameter int    DEPTH     = 512,   // doublewords (512 = 4 KB, as the macros)
    parameter int    STALL_PCT = 0,     // share of cycles with rd_ready = 0 (tests)
    parameter string INIT_FILE = "",    // $readmemh file, one doubleword per line
    localparam int   IDX_W     = $clog2(DEPTH)
) (
    input  logic       clk,
    input  logic       reset,

    // Read port
    input  logic       rd_valid,
    output logic       rd_ready,
    input  xlen_t      rd_addr,         // aligned to 8 bytes
    output logic       rd_resp_valid,
    output xlen_t      rd_resp_data,

    // Write port (the store buffer)
    input  logic       wr_valid,
    output logic       wr_ready,
    input  dmem_wr_t   wr
);

  xlen_t mem [DEPTH];

  initial begin
    for (int i = 0; i < DEPTH; i++) mem[i] = '0;
    if (INIT_FILE != "") $readmemh(INIT_FILE, mem);
  end

  // Only the index bits that fit the depth are used: addresses wrap.
  // Fields of the write, read once (Icarus: no struct field read inside an
  // always_* block).
  xlen_t      wr_addr, wr_data;
  logic [7:0] wr_strb;
  assign wr_addr = wr.addr;
  assign wr_data = wr.data;
  assign wr_strb = wr.strb;

  logic [IDX_W-1:0] rd_i, wr_i;
  assign rd_i = IDX_W'(dw_of(rd_addr));
  assign wr_i = IDX_W'(dw_of(wr_addr));

  logic rd_go, wr_go;
  assign rd_go    = rd_valid && rd_ready;
  assign wr_ready = !(rd_go && (rd_i == wr_i));   // same row of the array
  assign wr_go    = wr_valid && wr_ready;

  // Byte enables as a bit mask (no variable index followed by a second
  // select: Icarus).
  xlen_t wr_mask;
  for (genvar b = 0; b < 8; b++) begin : g_mask
    assign wr_mask[8*b +: 8] = {8{wr_strb[b]}};
  end

  // rd_ready: always 1, or dropped at random.
  logic stall_q;
  assign rd_ready = !stall_q;

  always_ff @(posedge clk) begin
    if (reset) stall_q <= 1'b0;
    else       stall_q <= (STALL_PCT > 0) && ($urandom_range(99) < STALL_PCT);
  end

  always_ff @(posedge clk)
    if (wr_go) mem[wr_i] <= (mem[wr_i] & ~wr_mask) | (wr_data & wr_mask);

  // Read pipeline: stage 0 takes the word at the accepting edge, the answer
  // leaves stage LAT-1.
  logic  pipe_valid [LAT];
  xlen_t pipe_data  [LAT];

  always_ff @(posedge clk) begin
    if (reset) begin
      for (int s = 0; s < LAT; s++) pipe_valid[s] <= 1'b0;
    end else begin
      pipe_valid[0] <= rd_go;
      for (int s = 1; s < LAT; s++) pipe_valid[s] <= pipe_valid[s-1];
    end
  end

  always_ff @(posedge clk) begin
    if (rd_go) pipe_data[0] <= mem[rd_i];
    for (int s = 1; s < LAT; s++) pipe_data[s] <= pipe_data[s-1];
  end

  // The data is x outside the answer cycle, as the macro's: a requester that
  // reads it later, instead of keeping it, fails in simulation.
  assign rd_resp_valid = pipe_valid[LAT-1];
  assign rd_resp_data  = pipe_valid[LAT-1] ? pipe_data[LAT-1] : 'x;

endmodule
