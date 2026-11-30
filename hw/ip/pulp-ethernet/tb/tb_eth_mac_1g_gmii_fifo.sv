// Testbench for eth_mac_1g_gmii_fifo.
//
// Tests: good frame, MAC address filter (other address dropped, broadcast kept),
// bad FCS followed by a good frame, frame cut by gmii_rx_er, rx_tready backpressure
// with two frames queued, ERR_RX (no false set after a pop, W1C, set wins over clear).
// Not covered: resets during traffic, frames shorter than the address, TX path.
//
// The bad FCS test needs the modified axis_gmii_rx (tuser on the last FCS byte).

`timescale 1ns/1ps

module tb_eth_mac_1g_gmii_fifo;

  // clk125_out from the AMD core; clk_125_0 (~5 MHz) and clk_i (10 MHz) as on the VCU118.
  // Periods are not multiples of each other, so the phases drift.
  localparam realtime T125  = 8.0;
  localparam realtime T1250 = 197.0;
  localparam realtime TI    = 101.0;
  localparam int unsigned LenWidth = 13;

  // [7:0] = first byte on the wire (same order as astral's mac_address)
  localparam logic [47:0] MyMac    = 48'h01_00_00_00_00_02;  // 02:00:00:00:00:01
  localparam logic [47:0] OtherMac = 48'h99_00_00_00_00_02;  // 02:00:00:00:00:99

  typedef logic [7:0] frame_t[$];

  // ---------------------------------------------------------------------------
  // Clocks, DUT
  // ---------------------------------------------------------------------------

  logic clk125_out = 1'b0, clk_125_0 = 1'b0, clk_i = 1'b0;
  always #(T125/2)  clk125_out = ~clk125_out;
  always #(T1250/2) clk_125_0  = ~clk_125_0;
  always #(TI/2)    clk_i      = ~clk_i;

  logic rst_125_out, rst_ni;

  logic [7:0] gmii_txd;
  logic       gmii_tx_en, gmii_tx_er;
  logic [7:0] gmii_rxd   = '0;
  logic       gmii_rx_dv = 1'b0, gmii_rx_er = 1'b0;

  logic [7:0] tx_tdata  = '0;
  logic       tx_tvalid = 1'b0, tx_tlast = 1'b0, tx_tuser = 1'b0, tx_tready;
  logic [7:0] rx_tdata;
  logic       rx_tvalid, rx_tlast, rx_tuser;
  logic       rx_tready = 1'b1;

  logic [LenWidth-1:0] rx_len;
  logic        rx_len_valid, rx_irq, err_rx;
  logic        err_rx_clr = 1'b0, req_valid = 1'b0, req_ready = 1'b0;
  logic [2:0]  src_proto   = '0;
  logic [47:0] mac_address = MyMac;
  logic        promiscuous = 1'b0;

  eth_mac_1g_gmii_fifo dut (
    .clk125_out     ( clk125_out   ),
    .rst_125_out    ( rst_125_out  ),
    .clk_125_0      ( clk_125_0    ),
    .clk_i          ( clk_i        ),
    .rst_ni         ( rst_ni       ),
    .gmii_txd       ( gmii_txd     ),
    .gmii_tx_en     ( gmii_tx_en   ),
    .gmii_tx_er     ( gmii_tx_er   ),
    .gmii_rxd       ( gmii_rxd     ),
    .gmii_rx_dv     ( gmii_rx_dv   ),
    .gmii_rx_er     ( gmii_rx_er   ),
    .sgmii_clk_en   ( 1'b1         ),   // 1000 Mb/s: enable always high
    .tx_tdata       ( tx_tdata     ),
    .tx_tvalid      ( tx_tvalid    ),
    .tx_tlast       ( tx_tlast     ),
    .tx_tuser       ( tx_tuser     ),
    .tx_tready      ( tx_tready    ),
    .rx_tdata       ( rx_tdata     ),
    .rx_tvalid      ( rx_tvalid    ),
    .rx_tlast       ( rx_tlast     ),
    .rx_tuser       ( rx_tuser     ),
    .rx_tready      ( rx_tready    ),
    .rx_len_o       ( rx_len       ),
    .rx_len_valid_o ( rx_len_valid ),
    .rx_irq_o       ( rx_irq       ),
    .err_rx_o       ( err_rx       ),
    .err_rx_clr_i   ( err_rx_clr   ),
    .req_valid_i    ( req_valid    ),
    .req_ready_i    ( req_ready    ),
    .src_proto_i    ( src_proto    ),
    .mac_address_i  ( mac_address  ),
    .promiscuous_i  ( promiscuous  )
  );

  // ---------------------------------------------------------------------------
  // Checks
  // ---------------------------------------------------------------------------

  int errors = 0;

  function automatic void check(bit cond, string msg);
    if (cond) begin
      $display("[ ok ] %s", msg);
    end else begin
      errors++;
      $display("[FAIL] %s   (t = %0t)", msg, $time);
    end
  endfunction

  function automatic bit same(frame_t a, frame_t b);
    if (a.size() != b.size()) return 1'b0;
    foreach (a[i]) if (a[i] !== b[i]) return 1'b0;
    return 1'b1;
  endfunction

  // ---------------------------------------------------------------------------
  // Frames
  // ---------------------------------------------------------------------------

  // Standard Ethernet FCS (reflected CRC-32, init all ones, final inversion).
  // Sent least significant byte first.
  function automatic logic [31:0] eth_fcs(frame_t d);
    logic [31:0] crc = 32'hFFFF_FFFF;
    foreach (d[i]) begin
      crc ^= {24'h0, d[i]};
      repeat (8) crc = crc[0] ? ((crc >> 1) ^ 32'hEDB8_8320) : (crc >> 1);
    end
    return ~crc;
  endfunction

  // destination (6) + source (6) + EtherType (2) + payload
  function automatic frame_t make_frame(logic [47:0] dst, int payload_len, logic [7:0] seed);
    frame_t f;
    for (int i = 0; i < 6; i++) f.push_back(dst[8*i +: 8]);
    for (int i = 0; i < 6; i++) f.push_back(8'(8'hA0 + i));
    f.push_back(8'h08);
    f.push_back(8'h00);
    for (int i = 0; i < payload_len; i++) f.push_back(8'(seed + i));
    return f;
  endfunction

  // What the MAC of the astral version puts in the stream: data + the 4 FCS bytes.
  function automatic frame_t with_fcs(frame_t d);
    logic [31:0] fcs = eth_fcs(d);
    frame_t f = d;
    for (int k = 0; k < 4; k++) f.push_back(fcs[8*k +: 8]);
    return f;
  endfunction

  // ---------------------------------------------------------------------------
  // GMII driver (clk125_out)
  // bad_fcs: flips one bit of the FCS. er_at: data byte index with gmii_rx_er = 1 (-1: none).
  // ---------------------------------------------------------------------------

  task automatic gmii_send(frame_t d, bit bad_fcs = 1'b0, int er_at = -1);
    frame_t w = with_fcs(d);
    if (bad_fcs) w[d.size()] ^= 8'h01;
    repeat (7) begin
      @(posedge clk125_out);
      gmii_rx_dv <= 1'b1; gmii_rxd <= 8'h55; gmii_rx_er <= 1'b0;
    end
    @(posedge clk125_out);
    gmii_rxd <= 8'hD5;
    foreach (w[i]) begin
      @(posedge clk125_out);
      gmii_rxd   <= w[i];
      gmii_rx_er <= (i == er_at);
    end
    @(posedge clk125_out);
    gmii_rx_dv <= 1'b0; gmii_rxd <= '0; gmii_rx_er <= 1'b0;
    repeat (12) @(posedge clk125_out);   // inter-frame gap
  endtask

  // ---------------------------------------------------------------------------
  // RX stream monitor (clk_125_0) and IRQ counter (clk_i)
  // ---------------------------------------------------------------------------

  frame_t rx_frames[$];
  bit     rx_tusers[$];
  frame_t cur;

  always @(posedge clk_125_0) begin
    if (rx_tvalid && rx_tready) begin
      cur.push_back(rx_tdata);
      if (rx_tlast) begin
        rx_frames.push_back(cur);
        rx_tusers.push_back(rx_tuser);
        cur.delete();
      end
    end
  end

  int irq_count = 0;
  always @(posedge clk_i) if (rx_irq) irq_count++;

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  task automatic wait_frames(int n, int max_cycles = 4000);
    int t = 0;
    while (rx_frames.size() < n && t < max_cycles) begin
      @(posedge clk_125_0);
      t++;
    end
  endtask

  task automatic wait_len_valid(int max_cycles = 4000);
    int t = 0;
    while (!rx_len_valid && t < max_cycles) begin
      @(posedge clk_i);
      t++;
    end
  endtask

  // RX request as eth_idma_wrap would issue it: accepted on the 2nd edge (pop).
  // hold_extra: req_valid stays high one more cycle with req_ready low.
  task automatic idma_rx_request(bit hold_extra = 1'b0);
    @(posedge clk_i);
    req_valid <= 1'b1; req_ready <= 1'b1; src_proto <= 3'h5;
    @(posedge clk_i);
    req_ready <= 1'b0;
    if (hold_extra) @(posedge clk_i);
    req_valid <= 1'b0; src_proto <= '0;
    repeat (2) @(posedge clk_i);
  endtask

  task automatic check_frame(frame_t exp, string tag);
    wait_frames(1);
    if (rx_frames.size() == 0) begin
      check(1'b0, {tag, ": frame received on rx_t*"});
    end else begin
      frame_t got = rx_frames.pop_front();
      bit     u   = rx_tusers.pop_front();
      check(same(got, exp), $sformatf("%s: frame content (%0d bytes received, %0d expected)",
                                      tag, got.size(), exp.size()));
      check(u == 1'b0, {tag, ": rx_tuser = 0 on tlast"});
    end
  endtask

  task automatic pop_and_check_len(int exp_len, string tag);
    wait_len_valid();
    check(rx_len_valid, {tag, ": IDMA_RX_EN = 1"});
    check(rx_len == exp_len, $sformatf("%s: length %0d (expected %0d)", tag, rx_len, exp_len));
    idma_rx_request();
  endtask

  // Empty everything between tests.
  task automatic drain();
    repeat (300) @(posedge clk_i);   // let pending frames and lengths arrive
    while (rx_len_valid) idma_rx_request();
    rx_frames.delete();
    rx_tusers.delete();
    repeat (5) @(posedge clk_i);
    irq_count = 0;
  endtask

  task automatic do_reset();
    rst_125_out = 1'b1;
    rst_ni      = 1'b0;
    repeat (5) @(posedge clk_i);
    rst_ni <= 1'b1;
    @(posedge clk125_out);
    rst_125_out <= 1'b0;
    // the length FIFO runs its clear sequence; the RX FIFO is held in reset meanwhile
    wait (dut.len_clear_pending_q == 1'b0);
    repeat (20) @(posedge clk_i);
  endtask

  // ---------------------------------------------------------------------------
  // Test sequence
  // ---------------------------------------------------------------------------

  initial begin
    frame_t f0, f1, fa, fb;

    do_reset();
    check(!rx_len_valid && !err_rx && irq_count == 0,
          "after reset: length FIFO empty, ERR_RX = 0, no IRQ");

    // --- good frame ---------------------------------------------------------
    $display("--- good_frame: one good frame to our address");
    irq_count = 0;
    f0 = make_frame(MyMac, 46, 8'h10);           // 60 data bytes + 4 FCS = 64
    gmii_send(f0);
    check_frame(with_fcs(f0), "good_frame");
    pop_and_check_len(f0.size() + 4, "good_frame");
    repeat (10) @(posedge clk_i);
    check(!rx_len_valid, "good_frame: IDMA_RX_EN back to 0 after the pop");
    check(irq_count == 1, $sformatf("good_frame: %0d IRQ pulse(s), expected 1", irq_count));
    check(!err_rx, "good_frame: ERR_RX = 0");

    // --- MAC filter ---------------------------------------------
    $display("--- filter_other: frame to another address, promiscuous off -> dropped");
    drain();
    gmii_send(make_frame(OtherMac, 46, 8'h20));
    repeat (300) @(posedge clk_i);
    check(rx_frames.size() == 0, "filter_other: no frame on rx_t*");
    check(!rx_len_valid && irq_count == 0, "filter_other: no length, no IRQ");

    $display("--- filter_bcast: broadcast frame -> kept");
    drain();
    f0 = make_frame(48'hFFFF_FFFF_FFFF, 46, 8'h30);
    gmii_send(f0);
    check_frame(with_fcs(f0), "filter_bcast");
    pop_and_check_len(f0.size() + 4, "filter_bcast");

    // --- bad FCS ------------------------------------------------------------
    $display("--- bad_fcs: bad FCS frame, then good frame");
    drain();
    f0 = make_frame(MyMac, 46, 8'h40);
    f1 = make_frame(MyMac, 50, 8'h50);
    gmii_send(f0, .bad_fcs(1'b1));
    gmii_send(f1);
    wait_frames(2, 600);
    check(rx_frames.size() == 1,
          $sformatf("bad_fcs: %0d frame(s) out, expected 1 (bad one dropped)", rx_frames.size()));
    check_frame(with_fcs(f1), "bad_fcs (good frame)");
    pop_and_check_len(f1.size() + 4, "bad_fcs (good frame)");
    repeat (20) @(posedge clk_i);
    check(!rx_len_valid, "bad_fcs: exactly one length");

    // --- rx_er --------------------------------------------------------------
    $display("--- rx_er: frame cut by gmii_rx_er, then good frame");
    drain();
    f1 = make_frame(MyMac, 46, 8'h70);
    gmii_send(make_frame(MyMac, 46, 8'h60), .er_at(20));
    gmii_send(f1);
    wait_frames(2, 600);
    check(rx_frames.size() == 1,
          $sformatf("rx_er: %0d frame(s) out, expected 1 (cut one dropped)", rx_frames.size()));
    check_frame(with_fcs(f1), "rx_er (good frame)");
    pop_and_check_len(f1.size() + 4, "rx_er (good frame)");
    repeat (20) @(posedge clk_i);
    check(!rx_len_valid, "rx_er: exactly one length");

    // --- backpressure ---------------------------------------------------------
    $display("--- backpressure: rx_tready low mid-frame while a second frame arrives");
    drain();
    fa = make_frame(MyMac, 46, 8'h80);           // 64 bytes with FCS
    fb = make_frame(MyMac, 61, 8'h90);           // 79 bytes with FCS (not a multiple of 4)
    fork
      begin
        gmii_send(fa);
        gmii_send(fb);
      end
      begin
        // stop the reader after 10 bytes of frame A
        while (cur.size() < 10) @(posedge clk_125_0);
        rx_tready <= 1'b0;
      end
    join
    repeat (200) @(posedge clk_125_0);           // ~40 us stopped, both frames in the RX FIFO
    check(rx_frames.size() == 0, "backpressure: no frame completed while rx_tready = 0");
    @(posedge clk_125_0);
    rx_tready <= 1'b1;
    wait_frames(2);
    check_frame(with_fcs(fa), "backpressure frame A");
    check_frame(with_fcs(fb), "backpressure frame B");
    pop_and_check_len(fa.size() + 4, "backpressure frame A");
    pop_and_check_len(fb.size() + 4, "backpressure frame B");
    repeat (20) @(posedge clk_i);
    check(!rx_len_valid, "backpressure: no lengths left");
    check(irq_count == 2, $sformatf("backpressure: %0d IRQ pulse(s), expected 2", irq_count));

    // --- ERR_RX -------------------------------------------------------------
    $display("--- err_rx");
    drain();
    gmii_send(make_frame(MyMac, 46, 8'hA0));
    wait_len_valid();
    idma_rx_request(.hold_extra(1'b1));          // pops the only length, req_valid high 1 more cycle
    repeat (5) @(posedge clk_i);
    check(!rx_len_valid, "err_rx: length FIFO empty after the pop");
    check(!err_rx, "err_rx: no false ERR_RX when req_valid stays high after the pop");

    @(posedge clk_i);                            // new RX request on an empty FIFO
    req_valid <= 1'b1; src_proto <= 3'h5; req_ready <= 1'b0;
    @(posedge clk_i);
    req_valid <= 1'b0; src_proto <= '0;
    @(posedge clk_i);
    check(err_rx, "err_rx: new RX request on an empty FIFO sets ERR_RX");

    err_rx_clr <= 1'b1;                          // W1C alone
    @(posedge clk_i);
    err_rx_clr <= 1'b0;
    @(posedge clk_i);
    check(!err_rx, "err_rx: W1C clears ERR_RX");

    @(posedge clk_i);                            // set and W1C in the same cycle
    req_valid <= 1'b1; src_proto <= 3'h5; err_rx_clr <= 1'b1;
    @(posedge clk_i);
    req_valid <= 1'b0; src_proto <= '0; err_rx_clr <= 1'b0;
    @(posedge clk_i);
    check(err_rx, "err_rx: set and W1C in the same cycle -> ERR_RX stays 1");
    err_rx_clr <= 1'b1;
    @(posedge clk_i);
    err_rx_clr <= 1'b0;

    drain();

    // --- result -------------------------------------------------------------
    if (errors == 0) $display("=== TEST PASSED ===");
    else             $display("=== TEST FAILED: %0d check(s) ===", errors);
    $finish;
  end

  initial begin
    #5ms;
    $display("[FAIL] watchdog timeout");
    $finish;
  end

endmodule
