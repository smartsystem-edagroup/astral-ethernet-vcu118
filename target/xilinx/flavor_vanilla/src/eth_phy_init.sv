// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51
//
// Start-up sequencer for the on-board DP83867 SGMII PHY of the VCU118.
//
// After reset it pulses the PHY reset pin, waits for the PHY to come out of
// reset, then performs a fixed list of MDIO writes:
//   - CFG4 (0x031)          = 0x0070 : SGMII autoneg timer 11 ms, test mode off
//   - SGMIICTL1 (0x0D3)     = 0x4000 : enable the 6-wire SGMII clock output
//   - 10M_SGMII_CFG (0x16F) = 0x0015 : clear the 10M SGMII rate adaptation bit
//   - ANAR (0x04)           = 0x0041 : advertise 10BASE-Te full duplex only
//   - CFG1 (0x09)           = 0x0000 : do not advertise 1000BASE-T
//   - BMCR (0x00)           = 0x1200 : autonegotiation on, restart autonegotiation
// Extended registers (address above 0x1F) are written through REGCR/ADDAR.
//
// Everything runs on a board clock that does not depend on the PHY, so the
// sequence can run while the SGMII clock from the PHY is still off.

module eth_phy_init #(
  // Clock cycles the PHY reset pin is held low (10 us at 50 MHz)
  parameter int unsigned RstPulseCycles = 500,
  // Clock cycles to wait after releasing the PHY reset (10 ms at 50 MHz)
  parameter int unsigned RstWaitCycles  = 500_000,
  // MDC half period is (MdcPrescale + 1) clock cycles (12.5 MHz at 50 MHz)
  parameter logic [7:0]  MdcPrescale    = 8'd1,
  // PHY address set by the board straps
  parameter logic [4:0]  PhyAddr        = 5'h03
) (
  input  logic clk_i,
  input  logic rst_ni,
  // PHY reset pin, active low
  output logic phy_reset_no,
  // MDIO pins
  output logic mdc_o,
  input  logic mdio_i,
  output logic mdio_o,
  output logic mdio_oe_o,
  // All writes accepted and the MDIO master is idle
  output logic done_o
);

  localparam int unsigned NumWrites = 15;
  localparam int unsigned CntWidth  = $clog2(RstWaitCycles + 1);

  // MDIO write list: {register address, data}
  function automatic logic [20:0] write_entry(input int unsigned idx);
    case (idx)
      // CFG4 (0x031) = 0x0070
      0:  return {5'h0D, 16'h001F};
      1:  return {5'h0E, 16'h0031};
      2:  return {5'h0D, 16'h401F};
      3:  return {5'h0E, 16'h0070};
      // SGMIICTL1 (0x0D3) = 0x4000
      4:  return {5'h0D, 16'h001F};
      5:  return {5'h0E, 16'h00D3};
      6:  return {5'h0D, 16'h401F};
      7:  return {5'h0E, 16'h4000};
      // 10M_SGMII_CFG (0x16F) = 0x0015
      8:  return {5'h0D, 16'h001F};
      9:  return {5'h0E, 16'h016F};
      10: return {5'h0D, 16'h401F};
      11: return {5'h0E, 16'h0015};
      // ANAR (0x04) = 0x0041
      12: return {5'h04, 16'h0041};
      // CFG1 (0x09) = 0x0000
      13: return {5'h09, 16'h0000};
      // BMCR (0x00) = 0x1200
      14: return {5'h00, 16'h1200};
      default: return {5'h00, 16'h0000};
    endcase
  endfunction

  typedef enum logic [1:0] {
    StRstPulse,
    StRstWait,
    StWrite,
    StDone
  } state_e;

  state_e state_q, state_d;
  logic [CntWidth-1:0] cnt_q, cnt_d;
  logic [3:0] idx_q, idx_d;

  logic        cmd_valid;
  logic        cmd_ready;
  logic [20:0] cmd_entry;
  logic        mdio_busy;
  logic        mdio_t;

  assign cmd_entry = write_entry(idx_q);
  assign cmd_valid = (state_q == StWrite);

  always_comb begin
    state_d = state_q;
    cnt_d   = cnt_q;
    idx_d   = idx_q;

    unique case (state_q)
      StRstPulse: begin
        if (cnt_q == CntWidth'(RstPulseCycles - 1)) begin
          cnt_d   = '0;
          state_d = StRstWait;
        end else begin
          cnt_d = cnt_q + 1;
        end
      end
      StRstWait: begin
        if (cnt_q == CntWidth'(RstWaitCycles - 1)) begin
          cnt_d   = '0;
          state_d = StWrite;
        end else begin
          cnt_d = cnt_q + 1;
        end
      end
      StWrite: begin
        if (cmd_ready) begin
          if (idx_q == 4'(NumWrites - 1)) begin
            state_d = StDone;
          end else begin
            idx_d = idx_q + 1;
          end
        end
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= StRstPulse;
      cnt_q   <= '0;
      idx_q   <= '0;
    end else begin
      state_q <= state_d;
      cnt_q   <= cnt_d;
      idx_q   <= idx_d;
    end
  end

  // PHY reset held low during the SoC reset and the pulse, registered output
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      phy_reset_no <= 1'b0;
    end else begin
      phy_reset_no <= (state_d != StRstPulse);
    end
  end

  mdio_master i_mdio_master (
    .clk            ( clk_i            ),
    .rst            ( !rst_ni          ),
    .cmd_phy_addr   ( PhyAddr          ),
    .cmd_reg_addr   ( cmd_entry[20:16] ),
    .cmd_data       ( cmd_entry[15:0]  ),
    .cmd_opcode     ( 2'b01            ),
    .cmd_valid      ( cmd_valid        ),
    .cmd_ready      ( cmd_ready        ),
    .data_out       (                  ),
    .data_out_valid (                  ),
    .data_out_ready ( 1'b1             ),
    .mdc_o          ( mdc_o            ),
    .mdio_i         ( mdio_i           ),
    .mdio_o         ( mdio_o           ),
    .mdio_t         ( mdio_t           ),
    .busy           ( mdio_busy        ),
    .prescale       ( MdcPrescale      )
  );

  assign mdio_oe_o = !mdio_t;
  assign done_o    = (state_q == StDone) && !mdio_busy;

endmodule
