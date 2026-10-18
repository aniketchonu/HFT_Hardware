# ============================================================================
# program_board.tcl - load a bitstream into the Nexys A7 over USB (Step 6b)
#
#   vivado -mode batch -source scripts/program_board.tcl                     (board_check)
#   vivado -mode batch -source scripts/program_board.tcl -tclargs smoke
#
# The board must be plugged in (the PROG/UART micro-USB port) and switched on.
# The design is lost when the board is switched off; run this again then.
# The program starts as soon as loading finishes, so start
# scripts/board_check.py first, or press the red CPU RESET button afterwards.
# ============================================================================

set root [file normalize [file join [file dirname [info script]] ..]]
set prog board_check
if {$argc > 0} { set prog [lindex $argv 0] }
set bit [file join $root build board $prog top_board.bit]
if {![file exists $bit]} {
    puts "ERROR: $bit not found. Build it first: vivado -mode batch -source scripts/build_board.tcl -tclargs $prog"
    exit 1
}

# open_hw_manager is the name since Vivado 2019.x; older versions call it open_hw
if {[catch {open_hw_manager}]} { open_hw }
connect_hw_server
if {[catch {open_hw_target}]} {
    puts "ERROR: no board found. Check the USB cable, the power switch, and that the cable drivers are installed."
    exit 1
}
set dev [lindex [get_hw_devices xc7a100t*] 0]
if {$dev eq ""} {
    puts "ERROR: the board was found but it has no xc7a100t on it (devices: [get_hw_devices])"
    exit 1
}
current_hw_device $dev
set_property PROGRAM.FILE $bit $dev
program_hw_devices $dev
puts "Programmed $dev with $bit"
close_hw_target
disconnect_hw_server
