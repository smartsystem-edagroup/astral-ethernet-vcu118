// GMII MAC + asynchronous FIFOs + RX length FIFO.
//
// Clock domains:
//   clk125_out : from the AMD PCS/PMA core. MAC, TX FIFO read side, RX FIFO write side,
//                MAC address filter, length counter, length FIFO write side.
//   clk_125_0  : framing_top / upsizer side. ONLY the axis_async_fifo ports live here.
//   clk_i      : iDMA and registers. Length FIFO read side, pop, IRQ, ERR_RX.
//
// Resets:
//   rst_125_out : active high, already synchronous to clk125_out (from the core).
//   rst_ni      : SoC reset, active low.

module eth_mac_1g_gmii_fifo #(
  parameter int unsigned TX_FIFO_ADDR_WIDTH = 12,
  parameter int unsigned RX_FIFO_ADDR_WIDTH = 12,
  parameter int unsigned LEN_FIFO_LOG_DEPTH = 7,
  // Length width = RX FIFO ADDR_WIDTH + 1 (frames up to 2**ADDR_WIDTH bytes are kept)
  localparam int unsigned LenWidth = RX_FIFO_ADDR_WIDTH + 1
) (
  // clocks and resets
  input  logic                clk125_out,
  input  logic                rst_125_out,
  input  logic                clk_125_0,
  input  logic                clk_i,
  input  logic                rst_ni,

  // GMII towards the AMD core - clk125_out
  output logic [7:0]          gmii_txd,
  output logic                gmii_tx_en,
  output logic                gmii_tx_er,
  input  logic [7:0]          gmii_rxd,
  input  logic                gmii_rx_dv,
  input  logic                gmii_rx_er,
  input  logic                sgmii_clk_en,

  // AXI-Stream towards framing_top / upsizer - clk_125_0
  input  logic [7:0]          tx_tdata,
  input  logic                tx_tvalid,
  input  logic                tx_tlast,
  input  logic                tx_tuser,     // 1 = abort
  output logic                tx_tready,
  output logic [7:0]          rx_tdata,
  output logic                rx_tvalid,
  output logic                rx_tlast,
  output logic                rx_tuser,
  input  logic                rx_tready,

  // towards iDMA and registers - clk_i
  output logic [LenWidth-1:0] rx_len_o,       // head of the length FIFO
  output logic                rx_len_valid_o, // IDMA_RX_EN (= dst_valid_o)
  output logic                rx_irq_o,       // RX interrupt, pulses
  output logic                err_rx_o,       // ERR_RX read
  input  logic                err_rx_clr_i,   // ERR_RX W1C pulse (write with 1 on that bit)
  input  logic                req_valid_i,
  input  logic                req_ready_i,
  input  logic [2:0]          src_proto_i,
  input  logic [47:0]         mac_address_i,  // [7:0] = first byte on the wire (as astral)
  input  logic                promiscuous_i
);

  localparam logic [2:0] SrcProtoEthRx = 3'h5;

  // ---------------------------------------------------------------------------
  // Signals
  // ---------------------------------------------------------------------------

  // MAC <-> TX FIFO (clk125_out)
  logic [7:0] mac_tx_tdata;
  logic       mac_tx_tvalid, mac_tx_tready, mac_tx_tlast, mac_tx_tuser;

  // MAC -> filter -> RX FIFO (clk125_out)
  logic [7:0] mac_rx_tdata;
  logic       mac_rx_tvalid, mac_rx_tlast, mac_rx_tuser;
  logic       fifo_rx_s_tuser, fifo_rx_s_tready;
  logic       rx_beat;              // byte accepted by the RX FIFO
  logic       rx_good_frame;        // s_status_good_frame of the RX FIFO

  // Length FIFO
  logic       len_src_clear_pending;
  logic       len_src_ready;        // unused on purpose: the RX FIFO is held in reset instead
  logic       len_dst_clear_pending;

  // Resets
  logic       tx_fifo_async_rst;
  logic       rx_fifo_async_rst;
  logic       len_clear_pending_q;

  // ---------------------------------------------------------------------------
  // TX FIFO: clk_125_0 -> clk125_out
  // ---------------------------------------------------------------------------

  assign tx_fifo_async_rst = rst_125_out | ~rst_ni;

  axis_async_fifo #(
    .ADDR_WIDTH     ( TX_FIFO_ADDR_WIDTH ),
    .DATA_WIDTH     ( 8                  ),
    .KEEP_ENABLE    ( 0                  ),
    .LAST_ENABLE    ( 1                  ),
    .ID_ENABLE      ( 0                  ),
    .DEST_ENABLE    ( 0                  ),
    .USER_ENABLE    ( 1                  ),
    .USER_WIDTH     ( 1                  ),
    .FRAME_FIFO     ( 1                  ),  // the MAC cannot stop mid-frame on the wire
    .DROP_BAD_FRAME ( 1                  ),  // tuser = 1 on tlast = abort
    .DROP_WHEN_FULL ( 0                  )   // the sender stops on tready
  ) i_tx_fifo (
    .async_rst           ( tx_fifo_async_rst ),

    .s_clk               ( clk_125_0     ),
    .s_axis_tdata        ( tx_tdata      ),
    .s_axis_tkeep        ( 1'b1          ),
    .s_axis_tvalid       ( tx_tvalid     ),
    .s_axis_tready       ( tx_tready     ),
    .s_axis_tlast        ( tx_tlast      ),
    .s_axis_tid          ( '0            ),
    .s_axis_tdest        ( '0            ),
    .s_axis_tuser        ( tx_tuser      ),

    .m_clk               ( clk125_out    ),
    .m_axis_tdata        ( mac_tx_tdata  ),
    .m_axis_tkeep        (               ),
    .m_axis_tvalid       ( mac_tx_tvalid ),
    .m_axis_tready       ( mac_tx_tready ),
    .m_axis_tlast        ( mac_tx_tlast  ),
    .m_axis_tid          (               ),
    .m_axis_tdest        (               ),
    .m_axis_tuser        ( mac_tx_tuser  ),

    .s_status_overflow   (               ),
    .s_status_bad_frame  (               ),
    .s_status_good_frame (               ),
    .m_status_overflow   (               ),
    .m_status_bad_frame  (               ),
    .m_status_good_frame (               )
  );

  // ---------------------------------------------------------------------------
  // MAC (eth_mac_1g, astral version) - everything on clk125_out
  // ---------------------------------------------------------------------------

  eth_mac_1g i_mac (
    .rx_clk             ( clk125_out    ),
    .rx_rst             ( rst_125_out   ),
    .tx_clk             ( clk125_out    ),
    .tx_rst             ( rst_125_out   ),

    .tx_axis_tdata      ( mac_tx_tdata  ),
    .tx_axis_tvalid     ( mac_tx_tvalid ),
    .tx_axis_tready     ( mac_tx_tready ),
    .tx_axis_tlast      ( mac_tx_tlast  ),
    .tx_axis_tuser      ( mac_tx_tuser  ),

    .rx_axis_tdata      ( mac_rx_tdata  ),
    .rx_axis_tvalid     ( mac_rx_tvalid ),
    .rx_axis_tlast      ( mac_rx_tlast  ),
    .rx_axis_tuser      ( mac_rx_tuser  ),

    .gmii_rxd           ( gmii_rxd      ),
    .gmii_rx_dv         ( gmii_rx_dv    ),
    .gmii_rx_er         ( gmii_rx_er    ),
    .gmii_txd           ( gmii_txd      ),
    .gmii_tx_en         ( gmii_tx_en    ),
    .gmii_tx_er         ( gmii_tx_er    ),

    .rx_clk_enable      ( sgmii_clk_en  ),
    .tx_clk_enable      ( sgmii_clk_en  ),
    .rx_mii_select      ( 1'b0          ),  // 8-bit interface at every speed
    .tx_mii_select      ( 1'b0          ),

    .rx_error_bad_frame (               ),  // left unconnected
    .rx_error_bad_fcs   (               ),
    .rx_fcs_reg         (               ),
    .tx_fcs_reg         (               ),

    .ifg_delay          ( 8'd12         ),  // minimum of the standard

    .tx_busy            (               ),
    .rx_complete        (               ),
    .eth_len            (               ),  // replaced by the length FIFO
    .dma_en             (               )
  );

  // ---------------------------------------------------------------------------
  // MAC address filter + length counter - clk125_out
  // ---------------------------------------------------------------------------

  // mac_address / promiscuous: clk_i -> clk125_out, 2 flip-flops per bit.
  // A mixed value during a change misfilters at most one frame; filter and length
  // both decide at the RX FIFO input, so frames and lengths stay aligned.
  (* ASYNC_REG = "TRUE" *) logic [48:0] cfg_sync1_q;
  (* ASYNC_REG = "TRUE" *) logic [48:0] cfg_sync2_q;
  logic [47:0] mac_addr_sync;
  logic        promiscuous_sync;

  always_ff @(posedge clk125_out or posedge rst_125_out) begin
    if (rst_125_out) begin
      cfg_sync1_q <= '0;
      cfg_sync2_q <= '0;
    end else begin
      cfg_sync1_q <= {promiscuous_i, mac_address_i};
      cfg_sync2_q <= cfg_sync1_q;
    end
  end

  assign {promiscuous_sync, mac_addr_sync} = cfg_sync2_q;

  // One shared byte counter: counts bytes ACCEPTED by the RX FIFO
  // (tvalid && tready), cleared on every tlast and by rst_125_out.
  logic [LenWidth-1:0] byte_cnt_q;
  logic [39:0]         dest_bytes_q;   // bytes 0..4 of the destination address
  logic [47:0]         dest_addr;      // valid on the beat where byte_cnt_q == 5
  logic                dest_accept;
  logic                reject_now;     // verdict on the 6th byte, same cycle
  logic                reject_q;       // verdict held until tlast
  logic [LenWidth-1:0] len_capture_q;  // counter + 1, captured on tlast

  assign rx_beat   = mac_rx_tvalid & fifo_rx_s_tready;

  // [7:0] = first byte on the wire, same order as astral's mac_address
  assign dest_addr = {mac_rx_tdata, dest_bytes_q};

  // multicast prefix 01:00:5E in the FIRST three bytes on the wire (corrected
  // with respect to framing_top.sv, which checks bytes 4-6), broadcast, own address,
  // promiscuous.
  assign dest_accept = (dest_addr[23:0] == 24'h5E_00_01)
                     | (&dest_addr)
                     | (dest_addr == mac_addr_sync)
                     | promiscuous_sync;

  assign reject_now = rx_beat & (byte_cnt_q == LenWidth'(5)) & ~dest_accept;

  always_ff @(posedge clk125_out or posedge rst_125_out) begin
    if (rst_125_out) begin
      byte_cnt_q    <= '0;
      dest_bytes_q  <= '0;
      reject_q      <= 1'b0;
      len_capture_q <= '0;
    end else if (rx_beat) begin
      if (mac_rx_tlast) begin
        byte_cnt_q    <= '0;
        reject_q      <= 1'b0;
        len_capture_q <= byte_cnt_q + LenWidth'(1);
      end else begin
        byte_cnt_q <= byte_cnt_q + LenWidth'(1);
        if (byte_cnt_q < LenWidth'(5)) begin
          dest_bytes_q[8*byte_cnt_q[2:0] +: 8] <= mac_rx_tdata;
        end
        if (reject_now) begin
          reject_q <= 1'b1;
        end
      end
    end
  end

  // on the tlast byte, tuser to the RX FIFO = MAC tuser OR verdict.
  // reject_now covers a frame whose tlast is exactly the 6th byte.
  assign fifo_rx_s_tuser = mac_rx_tlast ? (mac_rx_tuser | reject_q | reject_now)
                                        : mac_rx_tuser;

  // ---------------------------------------------------------------------------
  // RX FIFO: clk125_out -> clk_125_0
  // ---------------------------------------------------------------------------

  // the RX FIFO is held in reset while the length FIFO is clearing.
  // src_clear_pending_o is combinational inside cdc_reset_ctrlr (isolate_o = OR of
  // case-decoded signals): a glitch must not reach an asynchronous reset, so it is
  // registered first. The one-cycle delay is harmless: a frame committed in that
  // cycle is erased by the reset that follows, together with its lost length, and
  // it cannot be read out in one cycle (read side sees it only after pointer sync).
  // The flip-flop is forced to 1 while rst_125_out is high, so the reset does not
  // drop for a cycle when rst_125_out is released during a clear.
  always_ff @(posedge clk125_out or posedge rst_125_out) begin
    if (rst_125_out) begin
      len_clear_pending_q <= 1'b1;
    end else begin
      len_clear_pending_q <= len_src_clear_pending;
    end
  end

  assign rx_fifo_async_rst = rst_125_out | ~rst_ni | len_clear_pending_q;

  axis_async_fifo #(
    .ADDR_WIDTH           ( RX_FIFO_ADDR_WIDTH ),
    .DATA_WIDTH           ( 8                  ),
    .KEEP_ENABLE          ( 0                  ),
    .LAST_ENABLE          ( 1                  ),
    .ID_ENABLE            ( 0                  ),
    .DEST_ENABLE          ( 0                  ),
    .USER_ENABLE          ( 1                  ),
    .USER_WIDTH           ( 1                  ),
    .FRAME_FIFO           ( 1                  ),  // no partial frames
    .USER_BAD_FRAME_VALUE ( 1'b1               ),
    .USER_BAD_FRAME_MASK  ( 1'b1               ),
    .DROP_BAD_FRAME       ( 1                  ),
    .DROP_WHEN_FULL       ( 1                  )   // the MAC cannot be stopped in RX
  ) i_rx_fifo (
    .async_rst           ( rx_fifo_async_rst ),

    .s_clk               ( clk125_out       ),
    .s_axis_tdata        ( mac_rx_tdata     ),
    .s_axis_tkeep        ( 1'b1             ),
    .s_axis_tvalid       ( mac_rx_tvalid    ),
    .s_axis_tready       ( fifo_rx_s_tready ),
    .s_axis_tlast        ( mac_rx_tlast     ),
    .s_axis_tid          ( '0               ),
    .s_axis_tdest        ( '0               ),
    .s_axis_tuser        ( fifo_rx_s_tuser  ),

    .m_clk               ( clk_125_0        ),
    .m_axis_tdata        ( rx_tdata         ),
    .m_axis_tkeep        (                  ),
    .m_axis_tvalid       ( rx_tvalid        ),
    .m_axis_tready       ( rx_tready        ),  // the brake of the RX path is here
    .m_axis_tlast        ( rx_tlast         ),
    .m_axis_tid          (                  ),
    .m_axis_tdest        (                  ),
    .m_axis_tuser        ( rx_tuser         ),

    .s_status_overflow   (                  ),
    .s_status_bad_frame  (                  ),
    .s_status_good_frame ( rx_good_frame    ),  // the only source deciding frame AND length
    .m_status_overflow   (                  ),
    .m_status_bad_frame  (                  ),
    .m_status_good_frame (                  )
  );

  // ---------------------------------------------------------------------------
  // length FIFO: clk125_out -> clk_i
  // ---------------------------------------------------------------------------

  // Push one cycle after tlast, when the RX FIFO declares the frame kept.
  // len_capture_q was loaded on the tlast beat and the next tlast is at least an
  // IFG away, so it is stable during the push.
  logic                pop;
  logic                len_dst_valid;
  logic [LenWidth-1:0] len_dst_data;

  cdc_fifo_gray_clearable #(
    .T                    ( logic [LenWidth-1:0] ),
    .LOG_DEPTH            ( LEN_FIFO_LOG_DEPTH   ),
    .SYNC_STAGES          ( 3                    ),
    .CLEAR_ON_ASYNC_RESET ( 1                    )
  ) i_len_fifo (
    .src_rst_ni          ( ~rst_125_out          ),
    .src_clk_i           ( clk125_out            ),
    .src_clear_i         ( 1'b0                  ),
    .src_clear_pending_o ( len_src_clear_pending ),
    .src_data_i          ( len_capture_q         ),
    .src_valid_i         ( rx_good_frame         ),
    .src_ready_o         ( len_src_ready         ),

    .dst_rst_ni          ( rst_ni                ),
    .dst_clk_i           ( clk_i                 ),
    .dst_clear_i         ( 1'b0                  ),
    .dst_clear_pending_o ( len_dst_clear_pending ),
    .dst_data_o          ( len_dst_data          ),
    .dst_valid_o         ( len_dst_valid         ),
    .dst_ready_i         ( pop                   )
  );

  // Head of the FIFO and IDMA_RX_EN. rx_len_valid_o is combinational from
  // dst_valid_o: eth_idma_wrap uses this port (not the register copy) to reject RX
  // requests on an empty FIFO.
  assign rx_len_o       = len_dst_data;
  assign rx_len_valid_o = len_dst_valid;

  // pop when the iDMA accepts an RX request (a TX request does not pop).
  // The FIFO only completes the handshake when dst_valid_o is high.
  assign pop = req_valid_i & req_ready_i & (src_proto_i == SrcProtoEthRx);

  // ---------------------------------------------------------------------------
  // RX interrupt, ERR_RX - clk_i
  // ---------------------------------------------------------------------------

  logic len_valid_q;   // dst_valid_o one cycle ago
  logic popped_q;      // a pop really happened one cycle ago
  logic irq_q;
  logic err_rx_q;
  logic err_rx_set;
  logic req_valid_q;   // req_valid one cycle ago (edge detector)

  // NEW RX request (rising edge of req_valid) on an empty length FIFO.
  // A level check would set ERR_RX falsely if req_valid stays high one cycle after
  // the pop that empties the FIFO. The rejection in eth_idma_wrap must decide on the
  // same cycle and the same signal (rx_len_valid_o).
  assign err_rx_set = req_valid_i & ~req_valid_q
                    & (src_proto_i == SrcProtoEthRx) & ~len_dst_valid;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      len_valid_q <= 1'b0;
      popped_q    <= 1'b0;
      irq_q       <= 1'b0;
      err_rx_q    <= 1'b0;
      req_valid_q <= 1'b0;
    end else begin
      req_valid_q <= req_valid_i;
      len_valid_q <= len_dst_valid;
      popped_q    <= pop & len_dst_valid;
      // one pulse when the FIFO goes empty -> not empty, and one pulse after
      // every pop that leaves the FIFO not empty. Registered: no combinational
      // glitch reaches the synchronizers towards the PLIC.
      irq_q       <= (len_dst_valid & ~len_valid_q) | (popped_q & len_dst_valid);
      // Set wins over clear.
      err_rx_q    <= err_rx_set | (err_rx_q & ~err_rx_clr_i);
    end
  end

  assign rx_irq_o = irq_q;
  assign err_rx_o = err_rx_q;

endmodule
