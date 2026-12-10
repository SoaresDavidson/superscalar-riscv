// Unit testbench for data_mem (and, built with -DDATA_MEM_SRAM, for
// data_mem_sram over the sky130 SRAM macro model: `make test-sram`).
// Spec: wiki Memory.md, "Memória de dados síncrona".
//
// Inputs are driven 1 time unit after the rising edge and the outputs are
// sampled 1 unit before the next one: the macro model drives its read data
// only in the second half of the cycle after the request (negedge + DELAY)
// and turns it to x right after the following edge.
//
// A reference array and a queue of expected read responses check every
// response: a read accepted in a cycle returns the reference word as it was in
// that cycle (contract 2: a write accepted earlier is visible; contract 3: a
// write to the same doubleword in the same cycle waits).
//
// MODE picks the latency and how often rd_ready drops (data_mem only; the
// macro has latency 1 and is always ready):
//   MODE = 0: LAT = 1, rd_ready always 1
//   MODE = 1: LAT = 3, rd_ready always 1
//   MODE = 2: LAT = 2, rd_ready drops in about 30% of the cycles
//
// Cases:
//   D1  reset: no response
//   D2  a full write then a read of every doubleword used
//   D3  byte enable in every position (single bytes, halves, words)
//   D4  latency: with LAT = 1 the response comes in the next cycle
//   D5  read and write in the same cycle: different doublewords go together;
//       the same doubleword makes the write wait (wr_ready = 0)
//   D6  back-to-back reads, in order
//   D7  random reads and writes over a few doublewords
module data_mem_tb;
  import execute_pkg::*;
  import memory_pkg::*;

  parameter int MODE = 0;

  localparam int LAT       = (MODE == 1) ? 3 : (MODE == 2) ? 2 : 1;
  localparam int STALL_PCT = (MODE == 2) ? 30 : 0;
  localparam int N_DW      = 8;   // doublewords the test touches

  logic clk = 1'b0, reset;

  logic       rd_valid, rd_ready;
  xlen_t      rd_addr;
  logic       rd_resp_valid;
  xlen_t      rd_resp_data;
  logic       wr_valid, wr_ready;
  xlen_t      wr_addr, wr_data;
  logic [7:0] wr_strb;

  // The write port of the DUT, packed from the flat signals the cases drive.
  dmem_wr_t   wr;
  assign wr.addr = wr_addr;
  assign wr.data = wr_data;
  assign wr.strb = wr_strb;

  initial forever #5 clk = ~clk;

`ifdef DATA_MEM_SRAM
  localparam bit SRAM = 1'b1;
  data_mem_sram dut (.*);
`else
  localparam bit SRAM = 1'b0;
  data_mem #(.LAT(LAT), .STALL_PCT(STALL_PCT)) dut (.*);
`endif
`ifdef USE_SDF  // N3: delays of the LibreLane netlist (make test LEVEL=3)
  initial $sdf_annotate(`SDF_FILE, dut, , "sdf_annotate.log", "MAXIMUM");
`endif

  // ---------------------------------------------------------------------------
  // Checking
  // ---------------------------------------------------------------------------
  string cur;
  int    checks;

  task automatic chk(logic cond, string msg);
    checks++;
    if (cond !== 1'b1) $fatal(1, "[%s] %s", cur, msg);
  endtask

  // Reference: N_DW doublewords, spread over the address space (doubleword
  // 64 * i), so the index bits above bit 3 are exercised too.
  xlen_t ref_mem [N_DW];
  xlen_t exp_q [$];

  function automatic xlen_t addr_of(int i);
    return xlen_t'(i * 64 * 8);
  endfunction

  function automatic xlen_t strb_mask(logic [7:0] strb);
    xlen_t m;
    for (int b = 0; b < 8; b++) m[8*b +: 8] = {8{strb[b]}};
    return m;
  endfunction

  function automatic int idx_of(xlen_t a);
    for (int i = 0; i < N_DW; i++) if (addr_of(i) == a) return i;
    return -1;
  endfunction

  int   rd_accepts, wr_accepts;
  logic last_rd_acc, last_wr_acc;   // transfers of the cycle just sampled

  // Samples the outputs 1 unit before the edge: checks the response against
  // the queue, then records this cycle's transfers in the reference.
  task automatic sample();
    int ri, wi;
    logic same;
    ri = idx_of(rd_addr);
    wi = idx_of(wr_addr);
    same = rd_valid && rd_ready && wr_valid && (rd_addr == wr_addr);
    if (wr_valid)
      chk(wr_ready === !same, $sformatf("wr_ready %b with a read of the same doubleword %b", wr_ready, same));
    if (SRAM) chk(rd_ready === 1'b1, "the macro is always ready");
    if (rd_resp_valid) begin
      chk(exp_q.size() > 0, "no response is expected");
      if (exp_q.size() > 0) begin
        chk(rd_resp_data === exp_q[0],
            $sformatf("rd_resp_data %h, expected %h", rd_resp_data, exp_q[0]));
        void'(exp_q.pop_front());
      end
    end
    last_rd_acc = rd_valid && rd_ready;
    last_wr_acc = wr_valid && wr_ready;
    if (last_rd_acc) begin
      chk(ri >= 0, "the read address is one of the test's");
      exp_q.push_back(ref_mem[ri]);
      rd_accepts++;
    end
    if (last_wr_acc) begin
      chk(wi >= 0, "the write address is one of the test's");
      ref_mem[wi] = (ref_mem[wi] & ~strb_mask(wr_strb)) | (wr_data & strb_mask(wr_strb));
      wr_accepts++;
    end
  endtask

  // Runs one cycle with the current inputs.
  task automatic step();
    #8;            // drive time + 8 = 1 unit before the edge
    sample();
    @(posedge clk);
    #1;
  endtask

  task automatic idle();
    rd_valid = 1'b0;
    rd_addr  = '0;
    wr_valid = 1'b0;
    wr_addr  = '0;
    wr_data  = '0;
    wr_strb  = '0;
  endtask

  // Holds a read until it is accepted.
  task automatic read(int i);
    logic done;
    rd_valid = 1'b1;
    rd_addr  = addr_of(i);
    done     = 1'b0;
    for (int t = 0; t < 100 && !done; t++) begin
      step();
      done = last_rd_acc;
    end
    chk(done, "the read is accepted");
    rd_valid = 1'b0;
  endtask

  // Holds a write until it is accepted.
  task automatic write(int i, xlen_t d, logic [7:0] s);
    logic done;
    wr_valid = 1'b1;
    wr_addr  = addr_of(i);
    wr_data  = d;
    wr_strb  = s;
    done     = 1'b0;
    for (int t = 0; t < 100 && !done; t++) begin
      step();
      done = last_wr_acc;
    end
    chk(done, "the write is accepted");
    wr_valid = 1'b0;
  endtask

  // Idle cycles until every expected response has arrived.
  task automatic drain();
    idle();
    for (int t = 0; t < 100 && exp_q.size() > 0; t++) step();
    chk(exp_q.size() == 0, $sformatf("%0d responses missing", exp_q.size()));
  endtask

  // ---------------------------------------------------------------------------
  // Cases
  // ---------------------------------------------------------------------------
  initial begin
    checks     = 0;
    rd_accepts = 0;
    wr_accepts = 0;
    idle();

    // D1: after reset no response comes.
    cur   = "D1 reset";
    reset = 1'b1;
    @(posedge clk);
    #1;
    reset = 1'b0;
    for (int t = 0; t < 4; t++) begin
      step();
      chk(rd_resp_valid === 1'b0, "no response without a read");
    end

    // D2: every doubleword gets a full write, then is read back.
    cur = "D2 full write and read";
    for (int i = 0; i < N_DW; i++) begin
      ref_mem[i] = 'x;
      write(i, 64'h0101_0101_0101_0101 * (i + 1) ^ 64'hF0E1_D2C3_B4A5_9687, 8'hFF);
    end
    for (int i = 0; i < N_DW; i++) read(i);
    drain();

    // D3: byte enable in every position.
    cur = "D3 byte enable";
    for (int b = 0; b < 8; b++) begin
      write(1, 64'hAAAA_AAAA_AAAA_AAAA ^ (64'h11 << (8 * b)), 8'b1 << b);
      read(1);
    end
    for (int h = 0; h < 4; h++) begin
      write(2, {4{16'h5A00 + 16'(h)}}, 8'b11 << (2 * h));
      read(2);
    end
    for (int w = 0; w < 2; w++) begin
      write(3, {2{32'hC0DE_0000 + 32'(w)}}, 8'b1111 << (4 * w));
      read(3);
    end
    write(4, 64'h0, 8'h00);   // no byte enabled: the word does not change
    read(4);
    drain();

    // D4: with LAT = 1 and always ready, the response is in the next cycle.
    cur = "D4 latency";
    if (LAT == 1 && STALL_PCT == 0) begin
      rd_valid = 1'b1;
      rd_addr  = addr_of(5);
      step();
      chk(last_rd_acc, "accepted at once");
      rd_valid = 1'b0;
      #8;
      chk(rd_resp_valid === 1'b1, "response in the cycle after the accept");
      sample();
      @(posedge clk);
      #1;
      #8;
      chk(rd_resp_valid === 1'b0, "one response per read");
      sample();
      @(posedge clk);
      #1;
    end
    drain();

    // D5: read and write in the same cycle.
    cur = "D5 read and write together";
    for (int k = 0; k < 4; k++) begin
      // different doublewords: both go in the same cycle when the read is ready
      rd_valid = 1'b1;
      rd_addr  = addr_of(6);
      wr_valid = 1'b1;
      wr_addr  = addr_of(7);
      wr_data  = 64'h7777_0000_0000_0000 + 64'(k);
      wr_strb  = 8'hFF;
      step();
      if (last_rd_acc) chk(last_wr_acc, "a write to another doubleword does not wait");
      idle();
      drain();
    end
    for (int k = 0; k < 4; k++) begin
      // same doubleword: the read passes, the write waits for the next cycle
      rd_valid = 1'b1;
      rd_addr  = addr_of(6);
      wr_valid = 1'b1;
      wr_addr  = addr_of(6);
      wr_data  = 64'h6666_0000_0000_0000 + 64'(k);
      wr_strb  = 8'h0F;
      step();
      if (last_rd_acc) chk(!last_wr_acc, "the write waits for the read");
      if (last_rd_acc) begin
        rd_valid = 1'b0;
        step();
        chk(last_wr_acc, "the write goes in the next cycle");
      end
      idle();
      read(6);   // the write is visible now
      drain();
    end

    // D6: back-to-back reads come back in order.
    cur = "D6 back-to-back";
    for (int i = 0; i < N_DW; i++) begin
      rd_valid = 1'b1;
      rd_addr  = addr_of(i);
      step();
      if (!last_rd_acc) i--;
    end
    drain();

    // D7: random traffic.
    cur = "D7 random";
    for (int t = 0; t < 400; t++) begin
      rd_valid = ($urandom_range(99) < 60);
      rd_addr  = addr_of($urandom_range(N_DW - 1));
      wr_valid = ($urandom_range(99) < 50);
      wr_addr  = addr_of($urandom_range(N_DW - 1));
      wr_data  = {$urandom, $urandom};
      wr_strb  = 8'($urandom);
      step();
    end
    drain();

    chk(rd_accepts > 0 && wr_accepts > 0, "traffic happened");
    if (SRAM) $display("data_mem_tb (data_mem_sram): %0d checks, %0d reads, %0d writes. PASS",
                       checks, rd_accepts, wr_accepts);
    else      $display("data_mem_tb (MODE=%0d): %0d checks, %0d reads, %0d writes. PASS",
                       MODE, checks, rd_accepts, wr_accepts);
    $finish;
  end

  initial begin
    #500000;
    $fatal(1, "timeout");
  end

endmodule
