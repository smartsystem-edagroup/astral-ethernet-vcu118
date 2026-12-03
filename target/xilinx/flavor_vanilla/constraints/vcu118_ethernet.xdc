# Solderpad Hardware License, Version 0.51, see LICENSE for details.
# SPDX-License-Identifier: SHL-0.51
#
# On-board DP83867 Ethernet PHY of the VCU118 (U7), SGMII over LVDS.
# Imported only when building with GEN_ETHERNET=1.

# SGMII data and 625 MHz clock from the PHY (UG1224, Table 3-25)
set_property -dict {PACKAGE_PIN AU24 IOSTANDARD LVDS} [get_ports phy_sgmii_rx_p]
set_property -dict {PACKAGE_PIN AV24 IOSTANDARD LVDS} [get_ports phy_sgmii_rx_n]
set_property -dict {PACKAGE_PIN AU21 IOSTANDARD LVDS} [get_ports phy_sgmii_tx_p]
set_property -dict {PACKAGE_PIN AV21 IOSTANDARD LVDS} [get_ports phy_sgmii_tx_n]
set_property -dict {PACKAGE_PIN AT22 IOSTANDARD LVDS} [get_ports phy_sgmii_clk_p]
set_property -dict {PACKAGE_PIN AU22 IOSTANDARD LVDS} [get_ports phy_sgmii_clk_n]

# PHY reset and MDIO management interface
set_property -dict {PACKAGE_PIN BA21 IOSTANDARD LVCMOS18 SLEW SLOW DRIVE 8} [get_ports phy_reset_n]
set_property -dict {PACKAGE_PIN AV23 IOSTANDARD LVCMOS18 SLEW SLOW DRIVE 8} [get_ports phy_mdc]
set_property -dict {PACKAGE_PIN AR23 IOSTANDARD LVCMOS18 SLEW SLOW DRIVE 8 PULLUP TRUE} [get_ports phy_mdio]

# Slow, quasi-static pins: not timed against any clock
set_false_path -to   [get_ports {phy_reset_n phy_mdc phy_mdio}]
set_output_delay 0   [get_ports {phy_reset_n phy_mdc phy_mdio}]
set_false_path -from [get_ports phy_mdio]
set_input_delay 0    [get_ports phy_mdio]

# Clock domain crossings between the PCS/PMA client clock (125 MHz, from the
# PHY) and the peripheral domain. Every crossing goes through a synchronizer
# or an asynchronous FIFO: bound the datapath delay to one 125 MHz period so
# that Gray-coded pointer bits cannot skew by more than one destination cycle.
set eth_gmii_clk [get_clocks -of_objects [get_pins i_xlnx_gig_ethernet_pcs_pma/clk125_out]]
set_max_delay -datapath_only -from $eth_gmii_clk -to [get_clocks periph_domain_clk] 8.000
set_max_delay -datapath_only -from [get_clocks periph_domain_clk] -to $eth_gmii_clk 8.000
