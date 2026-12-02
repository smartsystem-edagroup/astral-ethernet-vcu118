// Copyright 2023 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51
//
// Authors:
// - Thiemo Zaugg <zauggth@ethz.ch>
// - Chaoqun Liang <chaoqun.liang@unibo.it>
//
// GMII version: the MAC, its asynchronous FIFOs and the RX length FIFO live in
// eth_mac_1g_gmii_fifo. The PHY side is a GMII interface towards an external
// PCS/PMA (SGMII) core. framing_top, rgmii_soc and rgmii_core are not used.

`include "axi_stream/assign.svh"
`include "axi_stream/typedef.svh"
`include "register_interface/typedef.svh"
`include "register_interface/assign.svh"

module eth_top #(

  /// AXI Stream Data Width
  parameter int unsigned DataWidth       = 64,
  /// AXI Stream Id Width
  parameter int unsigned IdWidth         = 0,
  /// AXI Stream Dest Width = 0
  parameter int unsigned DestWidth       = 0,
  /// AXI Stream User Width
  parameter int unsigned UserWidth       = 1,
    /// AXI Stream in request struct
  parameter type axi_stream_req_t        = logic,
  /// AXI Stream in response struct
  parameter type axi_stream_rsp_t        = logic,
  /// REGBUS
  parameter type reg2hw_itf_t            = logic,
  /// RX length width (from eth_mac_1g_gmii_fifo)
  localparam int unsigned LenWidth       = 13

) (
  // Register / iDMA clock (periph clock)
  input  wire                                  clk_i        ,
  input  wire                                  rst_ni       ,
  // Byte stream clock (downsizer, upsizer, FIFO ports on this side)
  input  wire                                  clk_125_0_i  ,
  // GMII towards the PCS/PMA core, all on clk125_out
  input  wire                                  clk125_out   ,
  input  wire                                  rst_125_out  ,
  input  wire                                  sgmii_clk_en ,
  output wire     [7:0]                        gmii_txd     ,
  output wire                                  gmii_tx_en   ,
  output wire                                  gmii_tx_er   ,
  input  wire     [7:0]                        gmii_rxd     ,
  input  wire                                  gmii_rx_dv   ,
  input  wire                                  gmii_rx_er   ,
  // AXIS TX/RX (clk_125_0_i)
  input  axi_stream_req_t                      tx_axis_req_i,
  output axi_stream_rsp_t                      tx_axis_rsp_o,
  output axi_stream_req_t                      rx_axis_req_o,
  input  axi_stream_rsp_t                      rx_axis_rsp_i,
  // iDMA handshake (clk_i)
  input  logic                                 idma_req_ready,
  // Reg configs (clk_i)
  input  reg2hw_itf_t                          reg2hw_i     ,
  // RX length interface (clk_i)
  output logic [LenWidth-1:0]                  rx_len_o     ,
  output logic                                 rx_len_valid_o,
  output logic                                 eth_rx_irq_o
);

// ---------------- axis streams for the byte side ----------------------
  localparam int unsigned FramingDataWidth = 8;
  localparam int unsigned FramingIdWidth   = IdWidth;
  localparam int unsigned FramingDestWidth = DestWidth;
  localparam int unsigned FramingUserWidth = 1;

// AXI stream channels typedefs
  typedef logic [FramingDataWidth-1:0]   framing_tdata_t;
  typedef logic [FramingDataWidth/8-1:0] framing_tstrb_t;
  typedef logic [FramingDataWidth/8-1:0] framing_tkeep_t;
  typedef logic [FramingIdWidth-1:0]     framing_tid_t;
  typedef logic [FramingDestWidth-1:0]   framing_tdest_t;
  typedef logic [FramingUserWidth-1:0]   framing_tuser_t;

  `AXI_STREAM_TYPEDEF_ALL(s_framing, framing_tdata_t, framing_tstrb_t, framing_tkeep_t, framing_tid_t, framing_tdest_t, framing_tuser_t)

// AXI stream signals
  s_framing_req_t s_framing_tx_req, s_framing_rx_req;
  s_framing_rsp_t s_framing_tx_rsp, s_framing_rx_rsp;

// ---------------- MAC + FIFOs ----------------------

  logic [7:0] rx_tdata;
  logic       rx_tvalid, rx_tlast, rx_tuser;

  eth_mac_1g_gmii_fifo i_eth_mac_1g_gmii_fifo (
    .clk125_out     ( clk125_out                         ),
    .rst_125_out    ( rst_125_out                        ),
    .clk_125_0      ( clk_125_0_i                        ),
    .clk_i          ( clk_i                              ),
    .rst_ni         ( rst_ni                             ),
    // GMII
    .gmii_txd       ( gmii_txd                           ),
    .gmii_tx_en     ( gmii_tx_en                         ),
    .gmii_tx_er     ( gmii_tx_er                         ),
    .gmii_rxd       ( gmii_rxd                           ),
    .gmii_rx_dv     ( gmii_rx_dv                         ),
    .gmii_rx_er     ( gmii_rx_er                         ),
    .sgmii_clk_en   ( sgmii_clk_en                       ),
    // TX stream from the downsizer
    .tx_tdata       ( s_framing_tx_req.t.data            ),
    .tx_tvalid      ( s_framing_tx_req.tvalid            ),
    .tx_tlast       ( s_framing_tx_req.t.last            ),
    .tx_tuser       ( s_framing_tx_req.t.user            ), // 1 = abort
    .tx_tready      ( s_framing_tx_rsp.tready            ),
    // RX stream to the upsizer
    .rx_tdata       ( rx_tdata                           ),
    .rx_tvalid      ( rx_tvalid                          ),
    .rx_tlast       ( rx_tlast                           ),
    .rx_tuser       ( rx_tuser                           ),
    .rx_tready      ( s_framing_rx_rsp.tready            ),
    // length FIFO, pop, IRQ
    .rx_len_o       ( rx_len_o                           ),
    .rx_len_valid_o ( rx_len_valid_o                     ),
    .rx_irq_o       ( eth_rx_irq_o                       ),
    .err_rx_o       (                                    ), // not in the register map yet
    .err_rx_clr_i   ( 1'b0                               ),
    // pop: the register value of req_valid (not gated), see eth_idma_wrap
    .req_valid_i    ( reg2hw_i.req_valid.q               ),
    .req_ready_i    ( idma_req_ready                     ),
    .src_proto_i    ( reg2hw_i.src_protocol.q            ),
    // MAC address filter
    .mac_address_i  ( {reg2hw_i.machi.upper_addr.q, reg2hw_i.low_addr.q} ),
    .promiscuous_i  ( reg2hw_i.machi.promiscuous.q       )
  );

  always_comb begin
    s_framing_rx_req        = '0;
    s_framing_rx_req.t.data = rx_tdata;
    s_framing_rx_req.t.last = rx_tlast;
    s_framing_rx_req.t.user = rx_tuser;
    s_framing_rx_req.t.strb = '1;
    s_framing_rx_req.t.keep = '1;
    s_framing_rx_req.tvalid = rx_tvalid;
  end

  axi_stream_dw_downsizer #(
    .DataWidthIn          ( DataWidth        ),
    .DataWidthOut         ( FramingDataWidth ),
    .IdWidth              ( IdWidth          ),
    .DestWidth            ( DestWidth        ),
    .UserWidth            ( UserWidth        ),
    .axi_stream_in_req_t  ( axi_stream_req_t ),
    .axi_stream_in_rsp_t  ( axi_stream_rsp_t ),
    .axi_stream_out_req_t ( s_framing_req_t  ),
    .axi_stream_out_rsp_t ( s_framing_rsp_t  )
  ) i_axi_stream_dw_downsizer (
    .clk_i      ( clk_125_0_i      ),
    .rst_ni     ( rst_ni           ),
    .in_req_i   ( tx_axis_req_i    ),
    .in_rsp_o   ( tx_axis_rsp_o    ),
    .out_req_o  ( s_framing_tx_req ),
    .out_rsp_i  ( s_framing_tx_rsp )
  );

  axi_stream_dw_upsizer #(
    .DataWidthIn           ( FramingDataWidth ),
    .DataWidthOut          ( DataWidth        ),
    .IdWidth               ( IdWidth          ),
    .DestWidth             ( DestWidth        ),
    .UserWidth             ( UserWidth        ),
    .axi_stream_in_req_t   ( s_framing_req_t  ),
    .axi_stream_in_rsp_t   ( s_framing_rsp_t  ),
    .axi_stream_out_req_t  ( axi_stream_req_t ),
    .axi_stream_out_rsp_t  ( axi_stream_rsp_t )
  ) i_axi_stream_dw_upsizer (
    .clk_i     ( clk_125_0_i       ),
    .rst_ni    ( rst_ni            ),
    .in_req_i  ( s_framing_rx_req  ),
    .in_rsp_o  ( s_framing_rx_rsp  ),
    .out_req_o ( rx_axis_req_o     ),
    .out_rsp_i ( rx_axis_rsp_i     )
  );

endmodule : eth_top
