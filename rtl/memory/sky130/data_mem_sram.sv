// Data memory over the sky130 SRAM macros, for synthesis (spec: wiki
// Memory.md, "Memória de dados síncrona"). Same ports as data_mem, latency 1,
// rd_ready always 1.
//
// Two sky130_sram_2kbyte_1rw1r_32x512_8 side by side make the 64-bit word:
// g_half[0] keeps bytes 0-3, g_half[1] bytes 4-7. Each macro has 512 words of
// 32 bits with a byte write mask, so the memory has 512 doublewords (4 KB),
// indexed by addr[11:3]. Port 0 (read/write) only writes; port 1 (read) is
// the load's read.
//
// The macro registers its inputs at the rising edge and drives the read data
// in the second half of the next cycle, until just after the following edge:
// the answer is valid in the cycle after the accept, and the load_pipe keeps
// it when the completion does not take it.
//
// A read and a write to the same row in the same cycle give an undefined word
// in the macro, so the write waits (wr_ready = 0), as in data_mem.
//
// This folder is outside the RTL list of make test and make lint. It keeps a
// copy of the macro's simulation model (sky130_sram_2kbyte_1rw1r_32x512_8.v,
// patched for Icarus); `make test-sram` runs data_mem_tb over both.
module data_mem_sram
  import execute_pkg::*;
  import memory_pkg::*;
(
    input  logic       clk,
    input  logic       reset,

    input  logic       rd_valid,
    output logic       rd_ready,
    input  xlen_t      rd_addr,
    output logic       rd_resp_valid,
    output xlen_t      rd_resp_data,

    input  logic       wr_valid,
    output logic       wr_ready,
    input  dmem_wr_t   wr
);

  // Fields of the write, read once (Icarus: no struct field read inside an
  // always_* block).
  xlen_t      wr_addr, wr_data;
  logic [7:0] wr_strb;
  assign wr_addr = wr.addr;
  assign wr_data = wr.data;
  assign wr_strb = wr.strb;

  logic [8:0] rd_i, wr_i;
  assign rd_i = 9'(dw_of(rd_addr));
  assign wr_i = 9'(dw_of(wr_addr));

  logic rd_go, wr_go;
  assign rd_ready = 1'b1;
  assign rd_go    = rd_valid;
  assign wr_ready = !(rd_go && (rd_i == wr_i));// só da 0 se forçar a escrita na mesma linha que a leitura, mesmo ciclo
  assign wr_go    = wr_valid && wr_ready;

  always_ff @(posedge clk) begin
    if (reset) rd_resp_valid <= 1'b0;
    else       rd_resp_valid <= rd_go;
  end

  for (genvar h = 0; h < 2; h++) begin : g_half
    logic [31:0] dout;
    logic [31:0] unused_dout0;   // port 0 only writes
`ifdef SYNTHESIS
    sky130_sram_2kbyte_1rw1r_32x512_8 u_sram (
`else
    sky130_sram_2kbyte_1rw1r_32x512_8 #(.VERBOSE(0)) u_sram (
`endif
        .clk0  (clk),
        .csb0  (!wr_go),
        .web0  (1'b0),
        .wmask0(wr_strb[4*h +: 4]),
        .addr0 (wr_i),
        .din0  (wr_data[32*h +: 32]),
        .dout0 (unused_dout0),
        .clk1  (clk),
        .csb1  (!rd_go),
        .addr1 (rd_i),
        .dout1 (dout)
    );
    assign rd_resp_data[32*h +: 32] = dout;
  end

endmodule
