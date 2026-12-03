# Solderpad Hardware License, Version 0.51, see LICENSE for details.
# SPDX-License-Identifier: SHL-0.51
#
# AMD 1G/2.5G Ethernet PCS/PMA core for the on-board DP83867 PHY of the
# VCU118: SGMII over LVDS (no transceiver), 625 MHz reference clock from the
# PHY, shared logic inside the core, no MDIO management interface.

set partNumber $::env(XILINX_PART)
set boardName  $::env(XILINX_BOARD_LONG)

set ipName xlnx_gig_ethernet_pcs_pma

create_project $ipName . -force -part $partNumber
set_property board_part $boardName [current_project]

create_ip -name gig_ethernet_pcs_pma -vendor xilinx.com -library ip -version 16.2 -module_name $ipName
set_property -dict [list CONFIG.Standard {SGMII} \
                         CONFIG.Physical_Interface {LVDS} \
                         CONFIG.Management_Interface {false} \
                         CONFIG.SupportLevel {Include_Shared_Logic_in_Core} \
                         CONFIG.LvdsRefClk {625} \
                         CONFIG.TxLane0_Placement {DIFF_PAIR_2} \
                         CONFIG.RxLane0_Placement {DIFF_PAIR_0} \
                         CONFIG.Tx_In_Upper_Nibble {0} \
                   ] [get_ips $ipName]

generate_target {instantiation_template} [get_files ./$ipName.srcs/sources_1/ip/$ipName/$ipName.xci]
generate_target all [get_files  ./$ipName.srcs/sources_1/ip/$ipName/$ipName.xci]
create_ip_run [get_files -of_objects [get_fileset sources_1] ./$ipName.srcs/sources_1/ip/$ipName/$ipName.xci]
launch_run -jobs 8 ${ipName}_synth_1
wait_on_run ${ipName}_synth_1
