// Self-checking unit test for the Branch Unit (rtl/execute/branch_unit.sv).
//
// Timing convention: the testbench drives inputs on the falling edge and the
// DUT samples on the rising edge. A monitor checks every output handshake
// (resp_valid && resp_ready) against a FIFO of expected responses, so a
// response that is lost, duplicated, reordered or wrong fails the test. On
// every rising edge it also checks that redirect.valid is high only together
// with an accepted response.
module branch_unit_tb;
  import execute_pkg::*;

  // ---------------------------------------------------------------------
  // DUT
  // ---------------------------------------------------------------------
  logic      clk = 1'b0;
  logic      reset;
  logic      flush;
  age_t      flush_age;
  logic      req_valid;
  logic      req_ready;
  fu_req_t   req;
  logic      resp_valid;
  logic      resp_ready;
  fu_resp_t  resp;
  redirect_t redirect;

  branch_unit dut (
    .clk        (clk),
    .reset      (reset),
    .flush      (flush),
    .flush_age  (flush_age),
    .req_valid  (req_valid),
    .req_ready  (req_ready),
    .req        (req),
    .resp_valid (resp_valid),
    .resp_ready (resp_ready),
    .resp       (resp),
    .redirect   (redirect)
  );

  always #5 clk = ~clk;

  integer errors = 0;
  integer checks = 0;

  task automatic check(input logic cond, input string msg);
    checks++;
    if (!cond) begin
      $display("FAIL [t=%0t]: %s", $time, msg);
      errors++;
    end
  endtask

  // ---------------------------------------------------------------------
  // Expected-response FIFO and output monitor
  // ---------------------------------------------------------------------
  localparam int FIFO_D = 1024;
  age_t  exp_age   [FIFO_D];
  xlen_t exp_res   [FIFO_D];
  tag_t  exp_tag   [FIFO_D];
  logic  exp_wr    [FIFO_D];
  logic  exp_exc   [FIFO_D];
  logic  exp_redir [FIFO_D];
  xlen_t exp_rpc   [FIFO_D];
  integer head = 0, tail = 0;

  function automatic void push_expected(input age_t a, input xlen_t r,
                                        input tag_t t, input logic wr,
                                        input logic exc, input logic redir,
                                        input xlen_t rpc);
    exp_age[tail]   = a;
    exp_res[tail]   = r;
    exp_tag[tail]   = t;
    exp_wr[tail]    = wr;
    exp_exc[tail]   = exc;
    exp_redir[tail] = redir;
    exp_rpc[tail]   = rpc;
    tail++;
  endfunction

  // A flush removes the expected responses of instructions younger than
  // flush_age. In program order they are always at the tail of the FIFO.
  function automatic void kill_expected_younger(input age_t fa);
    while (tail > head && age_is_younger(exp_age[tail-1], fa)) tail--;
  endfunction

  always @(posedge clk) begin
    if (!reset) begin
      // redirect.valid never leaves without an accepted response
      if (redirect.valid && !(resp_valid && resp_ready)) begin
        $display("FAIL [t=%0t]: redirect.valid without an accepted response", $time);
        errors++;
      end
      if (resp_valid && resp_ready) begin
        if (head == tail) begin
          $display("FAIL [t=%0t]: unexpected output, age %0d", $time, resp.age);
          errors++;
        end else begin
          check(resp.age == exp_age[head],
                $sformatf("age: got %0d, expected %0d", resp.age, exp_age[head]));
          check(resp.result == exp_res[head],
                $sformatf("age %0d result: got %h, expected %h", resp.age, resp.result, exp_res[head]));
          check(resp.dst_tag == exp_tag[head],
                $sformatf("age %0d dst_tag: got %0d, expected %0d", resp.age, resp.dst_tag, exp_tag[head]));
          check(resp.wr_en == exp_wr[head],
                $sformatf("age %0d wr_en: got %b, expected %b", resp.age, resp.wr_en, exp_wr[head]));
          check(resp.exception == exp_exc[head],
                $sformatf("age %0d exception: got %b, expected %b", resp.age, resp.exception, exp_exc[head]));
          if (exp_exc[head])
            check(resp.cause == CAUSE_INST_MISALIGNED,
                  $sformatf("age %0d cause: got %0d, expected %0d", resp.age, resp.cause, CAUSE_INST_MISALIGNED));
          check(redirect.valid == exp_redir[head],
                $sformatf("age %0d redirect.valid: got %b, expected %b", resp.age, redirect.valid, exp_redir[head]));
          if (exp_redir[head]) begin
            check(redirect.pc == exp_rpc[head],
                  $sformatf("age %0d redirect.pc: got %h, expected %h", resp.age, redirect.pc, exp_rpc[head]));
            check(redirect.age == exp_age[head],
                  $sformatf("age %0d redirect.age: got %0d", resp.age, redirect.age));
          end
          head++;
        end
      end
    end
  end

  // ---------------------------------------------------------------------
  // Driver
  // ---------------------------------------------------------------------
  age_t next_age = '0;

  // Presents one request and waits until it is accepted. Returns right
  // before the rising edge that performs the handshake. The expected
  // response is given by the caller.
  task automatic send(input exec_op_t op, input xlen_t a, input xlen_t b,
                      input xlen_t imm, input xlen_t pc,
                      input logic pt, input xlen_t ptg,
                      input tag_t t, input logic wr_en,
                      input xlen_t e_res, input logic e_exc,
                      input logic e_redir, input xlen_t e_rpc);
    @(negedge clk);
    req             = '0;
    req.op          = op;
    req.src1        = a;
    req.src2        = b;
    req.imm         = imm;
    req.pc          = pc;
    req.dst_tag     = t;
    req.wr_en       = wr_en;
    req.age         = next_age;
    req.pred_taken  = pt;
    req.pred_target = ptg;
    req_valid       = 1'b1;
    #1;
    while (!req_ready) begin
      @(negedge clk);
      #1;
    end
    push_expected(next_age, e_res, t, wr_en, e_exc, e_redir, e_rpc);
    next_age++;
  endtask

  // Conditional branch at PC_B with offset +OFF_B, predicted not taken (as the
  // Fetch does today). A taken branch is a misprediction to PC_B + OFF_B; a
  // not-taken one needs no redirect.
  localparam xlen_t PC_B  = 64'h0000_0000_0000_1000;
  localparam xlen_t OFF_B = 64'h0000_0000_0000_0040;

  task automatic br(input exec_op_t op, input xlen_t a, input xlen_t b,
                    input logic taken);
    send(op, a, b, OFF_B, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, taken, PC_B + OFF_B);
  endtask

  task automatic idle();
    @(negedge clk);
    req_valid = 1'b0;
  endtask

  // ---------------------------------------------------------------------
  // Reference model for the random test. The comparisons are written in a
  // different form from the obvious RTL: signed order flips the sign bit and
  // compares unsigned.
  // ---------------------------------------------------------------------
  localparam xlen_t SIGN = {1'b1, {(XLEN-1){1'b0}}};

  task automatic model(input exec_op_t op, input xlen_t a, input xlen_t b,
                                input xlen_t imm, input xlen_t pc,
                                input logic pt, input xlen_t ptg,
                                output xlen_t res, output logic exc,
                                output logic redir, output xlen_t rpc);
    logic  taken;
    xlen_t target, actual, predicted;
    taken  = 1'b0;
    target = pc + imm;
    case (op)
      BR_BEQ:  taken = (a ^ b) == '0;
      BR_BNE:  taken = (a ^ b) != '0;
      BR_BLT:  taken = (a ^ SIGN) <  (b ^ SIGN);
      BR_BGE:  taken = !((a ^ SIGN) < (b ^ SIGN));
      BR_BLTU: taken = a <  b;
      BR_BGEU: taken = !(a < b);
      BR_JALR: begin
        taken  = 1'b1;
        target = (a + imm) & ~xlen_t'(1);
      end
      default: taken = 1'b0;
    endcase
    actual    = taken ? target : pc + 64'd4;
    predicted = pt ? ptg : pc + 64'd4;
    exc       = taken && (target[1:0] != 2'b00);
    res       = exc ? target : pc + 64'd4;
    redir     = !exc && (actual != predicted);
    rpc       = actual;
  endtask

  // Sends one request whose expected response comes from the model.
  task automatic send_model(input exec_op_t op, input xlen_t a, input xlen_t b,
                            input xlen_t imm, input xlen_t pc,
                            input logic pt, input xlen_t ptg,
                            input tag_t t, input logic wr_en);
    xlen_t res, rpc;
    logic  exc, redir;
    model(op, a, b, imm, pc, pt, ptg, res, exc, redir, rpc);
    send(op, a, b, imm, pc, pt, ptg, t, wr_en, res, exc, redir, rpc);
  endtask

  // ---------------------------------------------------------------------
  // Random stimulus helpers
  // ---------------------------------------------------------------------
  integer seed = 32'h0B1A_7C55;
  logic   random_bp = 1'b0;

  always @(negedge clk) begin
    if (random_bp) resp_ready = ($random(seed) % 4) != 0;  // ready 75% of the time
  end

  localparam xlen_t MIN_S = {1'b1, {(XLEN-1){1'b0}}};  // most negative
  localparam xlen_t MAX_S = {1'b0, {(XLEN-1){1'b1}}};  // most positive
  localparam xlen_t ONES  = {XLEN{1'b1}};              // -1

  function automatic xlen_t random_operand();
    case ($random(seed) & 7)
      0:       return '0;
      1:       return ONES;
      2:       return MIN_S;
      3:       return MAX_S;
      4:       return xlen_t'(1);
      5:       return {32'h0000_0001, 32'h0};             // differs only above bit 31
      default: return {$random(seed), $random(seed)};
    endcase
  endfunction

  function automatic exec_op_t random_br_op();
    case (($random(seed) & 32'h7FFF_FFFF) % 7)
      0:       return BR_BEQ;
      1:       return BR_BNE;
      2:       return BR_BLT;
      3:       return BR_BGE;
      4:       return BR_BLTU;
      5:       return BR_BGEU;
      default: return BR_JALR;
    endcase
  endfunction

  // Mostly 4-byte aligned offsets, sometimes only 2-byte aligned
  // (B-type offsets are multiples of 2), positive and negative.
  function automatic xlen_t random_offset();
    xlen_t o;
    o = xlen_t'($signed($random(seed) % 4096));
    if (($random(seed) & 3) != 0) o = o & ~xlen_t'(3);
    else                          o = o & ~xlen_t'(1);
    return o;
  endfunction

  // ---------------------------------------------------------------------
  // Test sequence
  // ---------------------------------------------------------------------
  initial begin
    reset      = 1'b1;
    flush      = 1'b0;
    flush_age  = '0;
    req_valid  = 1'b0;
    req        = '0;
    resp_ready = 1'b1;
    repeat (2) @(negedge clk);
    reset = 1'b0;
    #1;
    check(resp_valid == 1'b0,     "after reset: resp_valid must be 0");
    check(redirect.valid == 1'b0, "after reset: redirect.valid must be 0");
    check(req_ready == 1'b1,      "after reset: req_ready must be 1");

    // ----- 1. Each conditional branch, taken and not taken -----
    // Predicted not taken: taken => redirect to PC_B + OFF_B.
    br(BR_BEQ,  64'd7, 64'd7, 1'b1);
    br(BR_BEQ,  64'd7, 64'd8, 1'b0);
    br(BR_BNE,  64'd7, 64'd8, 1'b1);
    br(BR_BNE,  64'd7, 64'd7, 1'b0);
    br(BR_BLT,  64'd3, 64'd5, 1'b1);
    br(BR_BLT,  64'd5, 64'd3, 1'b0);
    br(BR_BLT,  64'd5, 64'd5, 1'b0);   // equal is not less
    br(BR_BGE,  64'd5, 64'd3, 1'b1);
    br(BR_BGE,  64'd5, 64'd5, 1'b1);   // equal is greater-or-equal
    br(BR_BGE,  64'd3, 64'd5, 1'b0);
    br(BR_BLTU, 64'd3, 64'd5, 1'b1);
    br(BR_BLTU, 64'd5, 64'd3, 1'b0);
    br(BR_BGEU, 64'd5, 64'd5, 1'b1);
    br(BR_BGEU, 64'd3, 64'd5, 1'b0);

    // ----- 2. Signed vs unsigned: the same bits order differently -----
    br(BR_BLT,  ONES,  64'd1, 1'b1);   // -1 < 1
    br(BR_BLTU, ONES,  64'd1, 1'b0);   // 2^64-1 < 1 is false
    br(BR_BGE,  ONES,  64'd1, 1'b0);
    br(BR_BGEU, ONES,  64'd1, 1'b1);
    br(BR_BLT,  MIN_S, MAX_S, 1'b1);
    br(BR_BLTU, MIN_S, MAX_S, 1'b0);

    // ----- 3. 64-bit compare: operands that differ only above bit 31 -----
    br(BR_BEQ,  64'h0000_0001_0000_0000, 64'h0, 1'b0);
    br(BR_BNE,  64'h0000_0001_0000_0000, 64'h0, 1'b1);
    br(BR_BLTU, 64'h0000_0000_FFFF_FFFF, 64'h0000_0001_0000_0000, 1'b1);
    br(BR_BLT,  64'h0000_0001_0000_0000, 64'h0000_0000_7FFF_FFFF, 1'b0);
    br(BR_BLT,  64'hFFFF_FFFF_0000_0000, 64'h0000_0000_0000_0001, 1'b1);  // negative in 64 bits

    // ----- 4. Backward branch (negative offset) -----
    send(BR_BEQ, 64'd1, 64'd1, -64'sd16, 64'h2000, 1'b0, '0, '0, 1'b0,
         64'h2004, 1'b0, 1'b1, 64'h1FF0);

    // ----- 5. JALR: bit 0 cleared, link pc + 4, rd = x0 -----
    // jalr x1, 5(x10) with x10 = 0x3000: target 0x3005 -> 0x3004
    send(BR_JALR, 64'h3000, 64'd0, 64'd5, 64'h1000, 1'b0, '0, 6'd9, 1'b1,
         64'h1004, 1'b0, 1'b1, 64'h3004);
    // jalr x0, 0(x1): a return, does not write rd
    send(BR_JALR, 64'h0000_0001_0000_0100, 64'd0, 64'd0, 64'h1008, 1'b0, '0, '0, 1'b0,
         64'h100C, 1'b0, 1'b1, 64'h0000_0001_0000_0100);
    // negative immediate
    send(BR_JALR, 64'h3010, 64'd0, -64'sd16, 64'h1010, 1'b0, '0, 6'd12, 1'b1,
         64'h1014, 1'b0, 1'b1, 64'h3000);
    // same register as source and destination: jalr x5, 0(x5) -- the link is
    // pc + 4, the target comes from the old src1
    send(BR_JALR, 64'h4000, 64'd0, 64'd0, 64'h1018, 1'b0, '0, 6'd5, 1'b1,
         64'h101C, 1'b0, 1'b1, 64'h4000);

    // ----- 6. Prediction: correct ones need no redirect -----
    // predicted taken to the right target, taken
    send(BR_BEQ, 64'd1, 64'd1, OFF_B, PC_B, 1'b1, PC_B + OFF_B, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b0, '0);
    // predicted not taken, not taken
    send(BR_BNE, 64'd1, 64'd1, OFF_B, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b0, '0);
    // JALR predicted to the right target
    send(BR_JALR, 64'h3000, 64'd0, 64'd4, 64'h1000, 1'b1, 64'h3004, 6'd1, 1'b1,
         64'h1004, 1'b0, 1'b0, '0);

    // ----- 7. Prediction: the two wrong directions and a wrong target -----
    // predicted taken, not taken: redirect to pc + 4
    send(BR_BEQ, 64'd1, 64'd2, OFF_B, PC_B, 1'b1, PC_B + OFF_B, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b1, PC_B + 64'd4);
    // predicted taken to a wrong target, taken: redirect to the right target
    send(BR_BEQ, 64'd1, 64'd1, OFF_B, PC_B, 1'b1, 64'h9999_0000, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b1, PC_B + OFF_B);
    // JALR predicted to a stale target
    send(BR_JALR, 64'h3000, 64'd0, 64'd8, 64'h1000, 1'b1, 64'h3004, 6'd1, 1'b1,
         64'h1004, 1'b0, 1'b1, 64'h3008);
    // predicted taken whose target is pc + 4 (a branch to the next
    // instruction): the next PC is the same either way, no redirect
    send(BR_BEQ, 64'd1, 64'd2, 64'd4, PC_B, 1'b1, PC_B + 64'd4, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b0, '0);

    // ----- 8. Misaligned target -----
    // taken to pc + 6: exception, no redirect, target in result
    send(BR_BEQ, 64'd1, 64'd1, 64'd6, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd6, 1'b1, 1'b0, '0);
    // the same branch not taken: no exception
    send(BR_BEQ, 64'd1, 64'd2, 64'd6, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b0, '0);
    // JALR to src1 + imm = 0x3006: bit 0 is already 0, bit 1 is not
    send(BR_JALR, 64'h3000, 64'd0, 64'd6, 64'h1000, 1'b0, '0, 6'd1, 1'b1,
         64'h3006, 1'b1, 1'b0, '0);
    // JALR to 0x3007: bit 0 is cleared, bit 1 still makes it misaligned
    send(BR_JALR, 64'h3000, 64'd0, 64'd7, 64'h1000, 1'b0, '0, 6'd1, 1'b1,
         64'h3006, 1'b1, 1'b0, '0);
    idle();
    repeat (2) @(negedge clk);

    // ----- 9. Back-pressure: hold, no loss, no duplication, no early redirect -----
    resp_ready = 1'b0;
    // A: mispredicted taken branch, held at the output
    send(BR_BEQ, 64'd4, 64'd4, OFF_B, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b1, PC_B + OFF_B);
    @(negedge clk);
    // present B while A is held
    req.op = BR_BNE; req.src1 = 64'd1; req.src2 = 64'd2; req.age = next_age;
    req.pred_taken = 1'b0;
    repeat (3) begin
      #1;
      check(req_ready == 1'b0,       "back-pressure: req_ready must be 0 while output is held");
      check(resp_valid == 1'b1,      "back-pressure: held response must stay valid");
      check(redirect.valid == 1'b0,  "back-pressure: no redirect before the response is accepted");
      check(resp.age == next_age - 8'd1, "back-pressure: held response must not change");
      @(negedge clk);
    end
    resp_ready = 1'b1;                                   // A leaves, B enters
    #1;
    check(req_ready == 1'b1,      "back-pressure: req_ready must rise with resp_ready");
    check(redirect.valid == 1'b1, "back-pressure: redirect must rise when A is accepted");
    push_expected(next_age, PC_B + 64'd4, '0, 1'b0, 1'b0, 1'b1, PC_B + OFF_B);
    next_age++;
    idle();
    repeat (2) @(negedge clk);

    // ----- 10. Flush: an OLDER held branch survives, with its redirect -----
    resp_ready = 1'b0;
    next_age = 8'd10;
    send(BR_BEQ, 64'd1, 64'd1, OFF_B, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b1, PC_B + OFF_B);        // age 10, mispredicted
    idle();
    flush = 1'b1; flush_age = 8'd11;                     // flush from age 11
    #1;
    check(resp_valid == 1'b1, "flush: older branch (age 10) must survive a flush from age 11");
    @(negedge clk);
    flush = 1'b0;
    resp_ready = 1'b1;                                   // leaves with its redirect
    repeat (2) @(negedge clk);

    // ----- 11. Flush: a YOUNGER held branch and a younger incoming one die -----
    resp_ready = 1'b0;
    next_age = 8'd12;
    send(BR_BEQ, 64'd1, 64'd1, OFF_B, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b1, PC_B + OFF_B);        // age 12, would redirect
    @(negedge clk);
    flush = 1'b1; flush_age = 8'd11;
    kill_expected_younger(8'd11);
    resp_ready = 1'b1;                                   // even with ready high, nothing may leave
    req.age = 8'd13; req_valid = 1'b1;                   // younger request arriving during flush
    #1;
    check(resp_valid == 1'b0,     "flush: younger held branch (age 12) must be masked");
    check(redirect.valid == 1'b0, "flush: a killed branch must not redirect");
    @(negedge clk);
    flush = 1'b0;
    req_valid = 1'b0;
    #1;
    check(resp_valid == 1'b0, "flush: younger incoming request (age 13) must be dropped");
    repeat (2) @(negedge clk);

    // ----- 12. Flush across the age wraparound -----
    resp_ready = 1'b0;
    next_age = 8'd2;
    send(BR_BNE, 64'd1, 64'd2, OFF_B, PC_B, 1'b0, '0, '0, 1'b0,
         PC_B + 64'd4, 1'b0, 1'b1, PC_B + OFF_B);        // age 2
    @(negedge clk);
    req_valid = 1'b0;
    flush = 1'b1; flush_age = 8'd250;                    // 2 is younger than 250
    kill_expected_younger(8'd250);
    #1;
    check(resp_valid == 1'b0, "flush: age 2 is younger than 250 after wraparound");
    @(negedge clk);
    flush = 1'b0;
    resp_ready = 1'b1;
    repeat (2) @(negedge clk);

    // ----- 13. Random test against the model, with random back-pressure -----
    next_age = '0;
    random_bp = 1'b1;
    repeat (500) begin
      exec_op_t op;
      xlen_t    a, b, imm, pc, ptg, xa, xi;
      logic     pt;
      op  = random_br_op();
      a   = random_operand();
      b   = (($random(seed) & 3) == 0) ? a : random_operand();  // equal operands often
      imm = random_offset();
      pc  = {$random(seed), $random(seed)} & ~xlen_t'(3);
      pt  = $random(seed);
      // the prediction is right about half of the time
      xa  = (op == BR_JALR) ? ((a + imm) & ~xlen_t'(1)) : pc + imm;
      xi  = $random(seed);
      ptg = xi[0] ? xa : {$random(seed), $random(seed)} & ~xlen_t'(3);
      send_model(op, a, b, imm, pc, pt, ptg,
                 tag_t'($random(seed)), op == BR_JALR);
    end
    idle();
    random_bp = 1'b0;
    @(negedge clk);
    resp_ready = 1'b1;
    repeat (3) @(negedge clk);

    // ----- End -----
    check(head == tail, $sformatf("%0d expected response(s) never came out", tail - head));
    if (errors == 0) $display("PASS branch_unit_tb (%0d checks)", checks);
    else $fatal(1, "%0d check(s) failed", errors);
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "timeout: the Branch Unit stopped accepting or producing responses");
  end
endmodule