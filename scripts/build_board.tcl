# ============================================================================
# build_board.tcl - make the bitstream for the Nexys A7-100T (Step 6b)
#
#   vivado -mode batch -source scripts/build_board.tcl                       (board_check)
#   vivado -mode batch -source scripts/build_board.tcl -tclargs smoke        (another program)
#   vivado -mode batch -source scripts/build_board.tcl -tclargs lane_demo explore
#       the same design with Vivado's harder-working place and route settings
#       (only if a normal build misses timing: same chip, same cycle counts, but
#       it takes longer; see docs/TIMING_LOG.md)
#
# The program is a folder in tb/vectors/core/ (imem.hex + dmem.hex), the same
# images the simulations run. They are baked into the block RAMs of the bitstream.
# That is core L's program; a program for three cores (Step 15) also has m/ and h/
# subfolders with core M's and core H's images. Cores without a program don't run
# (Vivado leaves them out of the chip). A program made for core H = the 3-stage core
# with the interrupt (Step 28, lane_demo3) has h/core_h_kind.txt = 1: then top_board.v
# gets CORE_H_KIND 1. Every other program builds exactly the same design as before.
#
# Steps: synthesis -> place -> route -> reports -> bitstream. No Vivado project,
# everything goes to build/board/<program>/:
#   top_board.bit        the bitstream (load it with scripts/program_board.tcl)
#   summary.txt          the numbers that matter (also printed at the end)
#   timing.rpt           full timing report
#   utilization.rpt      LUTs, flip-flops, block RAMs, DSPs
#   board_paths.vh       memory image paths for top_board.v (written here)
#
# Checks in the summary:
#   timing     WNS (worst setup slack) must be >= 0 at 50 MHz, and WHS >= 0
#   memories   8 x RAMB36 per core (I-BRAM 4 + D-BRAM 4) + the feed memory (2 x RAMB36,
#              or fewer RAMB18); if they came out as
#              LUTs, the memory code doesn't match Vivado's BRAM templates
#   DSPs       the 32 x 32 multiplier
#   latches    must be 0
# Takes about 5-10 minutes.
# ============================================================================

set root [file normalize [file join [file dirname [info script]] ..]]
set prog board_check
if {$argc > 0} { set prog [lindex $argv 0] }
set explore [expr {$argc > 1 && [lindex $argv 1] eq "explore"}]
set part xc7a100tcsg324-1

set vec [file join $root tb vectors core $prog]
set out [file join $root build board $prog]
foreach f {imem.hex dmem.hex} {
    if {![file exists [file join $vec $f]]} {
        puts "ERROR: [file join $vec $f] not found. Run: python model/gen_core_vectors.py"
        exit 1
    }
}
file mkdir $out

# memory image paths for top_board.v (absolute, forward slashes)
set fh [open [file join $out board_paths.vh] w]
puts $fh "// written by scripts/build_board.tcl for program $prog"
puts $fh "`define BOARD_IMEM_INIT \"[file join $vec imem.hex]\""
puts $fh "`define BOARD_DMEM_INIT \"[file join $vec dmem.hex]\""
# cores M and H (Step 15): their own images, if the program has them
set cores 1
foreach {sub bit name} {m 2 M h 4 H} {
    if {[file exists [file join $vec $sub imem.hex]]} {
        puts $fh "`define BOARD_IMEM_INIT_$name \"[file join $vec $sub imem.hex]\""
        puts $fh "`define BOARD_DMEM_INIT_$name \"[file join $vec $sub dmem.hex]\""
        set cores [expr {$cores | $bit}]
    }
}
puts $fh "`define BOARD_CORES 3'd$cores"
# which core H (Step 28): 1 = the 3-stage core with the interrupt
set core_h_kind 0
set kf [file join $vec h core_h_kind.txt]
if {[file exists $kf]} { set kh [open $kf r]; set core_h_kind [string trim [read $kh]]; close $kh }
puts $fh "`define BOARD_CORE_H_KIND $core_h_kind"
set n_cores [expr {($cores & 1) + (($cores >> 1) & 1) + (($cores >> 2) & 1)}]
# cores with the same program image: Vivado puts two identical program memories
# (read-only, one port each) into the same block RAMs, one on each port (seen in
# Step 17), so each such pair needs 4 RAMB36 fewer
set images {}
foreach sub {"" m h} {
    set f [file join $vec $sub imem.hex]
    if {[file exists $f]} { set ih [open $f r]; lappend images [read $ih]; close $ih }
}
set rom_pairs 0
foreach img [lsort -unique $images] {
    set rom_pairs [expr {$rom_pairs + [llength [lsearch -all -exact $images $img]] / 2}]
}
# the market feed (Step 10): the program's own feed.hex, else the demo feed
set feed [file join $vec feed.hex]
if {![file exists $feed]} { set feed [file join $root tb vectors feed feed.hex] }
puts $fh "`define BOARD_FEED_INIT \"$feed\""
close $fh

# ---------------- sources ----------------
set src [concat [glob [file join $root rtl core *.v]] [glob [file join $root rtl core3 *.v]]]
foreach f {rtl/mem/imem_bram.v rtl/mem/dmem_bram.v rtl/periph/uart_tx.v rtl/periph/uart_rx.v
           rtl/periph/sync_fifo.v rtl/periph/uart_merger.v rtl/periph/seg7_pages.v rtl/mmio/mmio_devices.v rtl/mmio/market_regs.v
           rtl/mmio/mailbox3.v rtl/mem/shared_ram.v rtl/mem/arbiter3.v
           rtl/feed/feed_bram.v rtl/feed/msg_parser.v rtl/feed/feed_unit.v
           rtl/feed/classifier.v rtl/feed/dispatcher.v rtl/feed/market_lanes.v
           rtl/orderbook/book_side.v rtl/orderbook/order_book.v rtl/lanes/ema_unit.v rtl/lanes/mom_unit.v rtl/lanes/jump_unit.v rtl/lanes/risk_check.v rtl/top/hft_soc.v rtl/top/top_board.v} {
    lappend src [file join $root $f]
}
read_verilog $src
read_xdc [file join $root constraints nexys_a7.xdc]

# ---------------- synthesis + implementation ----------------
synth_design -top top_board -part $part \
    -include_dirs [list [file join $root rtl include] [file join $root rtl core] [file join $root rtl core3] $out] \
    -verilog_define BOARD_BUILD
opt_design
if {$explore} {
    place_design -directive ExtraTimingOpt
    phys_opt_design -directive AggressiveExplore
    route_design -directive Explore
    phys_opt_design -directive AggressiveExplore
} else {
    place_design
    phys_opt_design
    route_design
}

# ---------------- reports ----------------
report_timing_summary -max_paths 10 -file [file join $out timing.rpt]
report_utilization -file [file join $out utilization.rpt]

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
set worst [get_timing_paths -max_paths 1 -nworst 1 -setup]
set from [get_property STARTPOINT_PIN $worst]
set to   [get_property ENDPOINT_PIN $worst]
set n_ramb36 [llength [get_cells -hier -quiet -filter {REF_NAME =~ RAMB36*}]]
set n_ramb18 [llength [get_cells -hier -quiet -filter {REF_NAME =~ RAMB18*}]]
set n_dsp    [llength [get_cells -hier -quiet -filter {REF_NAME =~ DSP48*}]]
set n_lut    [llength [get_cells -hier -quiet -filter {REF_NAME =~ LUT*}]]
set n_ff     [llength [get_cells -hier -quiet -filter {REF_NAME =~ FD*}]]
set n_lutram [llength [get_cells -hier -quiet -filter {REF_NAME =~ RAM* && REF_NAME !~ RAMB*}]]
set n_latch  [llength [get_cells -hier -quiet -filter {REF_NAME =~ LD*}]]

set ok 1
set lines {}
lappend lines "program        $prog ($n_cores core(s))[expr {$explore ? ", explore settings" : ""}][expr {$core_h_kind ? ", core H = 3-stage core" : ""}]"
lappend lines "clock          50 MHz (20 ns)"
if {$wns >= 0} { lappend lines "timing  OK     WNS = $wns ns (setup slack, must be >= 0)" } else {
    lappend lines "timing  FAIL   WNS = $wns ns: the design is too slow for 50 MHz"; set ok 0 }
if {$whs >= 0} { lappend lines "hold    OK     WHS = $whs ns" } else {
    lappend lines "hold    FAIL   WHS = $whs ns"; set ok 0 }
lappend lines "worst path     $from -> $to"
# per core I-BRAM 4 + D-BRAM 4 x RAMB36 (4 fewer for each pair of cores with the same
# program image, see above), and the feed memory in block RAM too: up to 2 x RAMB36 or
# 4 x RAMB18 (fewer if bits that are 0 in every message get trimmed)
set bram_kbit [expr {36 * $n_ramb36 + 18 * $n_ramb18}]
set want [expr {8 * $n_cores - 4 * $rom_pairs}]
if {$n_ramb36 >= $want && $bram_kbit > $want * 36 && $bram_kbit <= ($want + 2) * 36} {
    lappend lines "BRAM    OK     $n_ramb36 x RAMB36 + $n_ramb18 x RAMB18 (I-BRAM + D-BRAM for $n_cores core(s), $rom_pairs program memory pair(s) shared, feed memory)" } else {
    lappend lines "BRAM    CHECK  $n_ramb36 x RAMB36, $n_ramb18 x RAMB18 (expected [expr {$want + 2}] x RAMB36: 8 per core, 4 fewer per shared program pair ($rom_pairs), feed 2)" }
if {$n_latch == 0} { lappend lines "latches OK     0" } else {
    lappend lines "latches FAIL   $n_latch latch cells (see utilization.rpt)"; set ok 0 }
lappend lines "DSP48          $n_dsp"
lappend lines "LUTs           $n_lut   (cells; utilization.rpt has the exact count of 63,400)"
lappend lines "flip-flops     $n_ff"
lappend lines "LUT-RAM cells  $n_lutram   (small memories built from LUTs: UART buffers, lane queues, shared RAM, register files)"

# ---------------- bitstream ----------------
write_bitstream -force [file join $out top_board.bit]
lappend lines "bitstream      [file join $out top_board.bit]"

set fh [open [file join $out summary.txt] w]
puts "\n================ BOARD BUILD SUMMARY ================"
foreach l $lines { puts $l; puts $fh $l }
if {$ok} { puts "RESULT: OK, ready to program (scripts/program_board.tcl)"; puts $fh "RESULT: OK" } else {
    puts "RESULT: PROBLEMS, see above. The bitstream was still written, but it may not work."
    puts $fh "RESULT: PROBLEMS" }
puts "====================================================="
close $fh
