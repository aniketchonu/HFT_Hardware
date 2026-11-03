// ============================================================================
// mmio_map.vh - memory map. ONE place for every address.
//
//   0x0000_0000  I-BRAM  (program, 16 KB per core)
//   0x0001_0000  D-BRAM  (data, rodata, stack, 16 KB shared)
//   0xF000_0xxx  devices (MMIO). addr[31:28]==F selects MMIO.
//                addr[11:8] = group: 0 global, 1 lane L, 2 lane M, 3 lane H, F perf
//                addr[15:12] = 1: the shared RAM (0xF000_1000, 1 KB, Step 14)
//                addr[7:4]  = device inside the global group
//                addr[3:0]  = register (word aligned: 0,4,8,C)
//
// scripts/gen_headers.py copies every `define ADDR_* / MEM_* / *_OFF line into
// sw/lib/mmio_map.h and model/hw_defs.py.
// ============================================================================
`ifndef MMIO_MAP_VH
`define MMIO_MAP_VH

// ---- memories ----
`define MEM_IMEM_BASE      32'h0000_0000
`define MEM_IMEM_BYTES     16384
`define MEM_DMEM_BASE      32'h0001_0000
`define MEM_DMEM_BYTES     16384

// ---- MMIO decode fields ----
`define MMIO_PREFIX        4'hF
`define MMIO_GRP_GLOBAL    4'h0
`define MMIO_GRP_LANE_L    4'h1
`define MMIO_GRP_LANE_M    4'h2
`define MMIO_GRP_LANE_H    4'h3
`define MMIO_GRP_PERF      4'hF

// ---- global devices (group 0), base addresses ----
`define ADDR_UART          32'hF000_0000
`define ADDR_CYCLE         32'hF000_0040
`define ADDR_MAILBOX       32'hF000_0050
`define ADDR_CLASSIFIER    32'hF000_0060
`define ADDR_FEED_CTRL     32'hF000_0070
`define ADDR_SEG           32'hF000_0080   // the 8-digit display (seg7_pages.v): 8 pages, core L only
`define ADDR_SYS           32'hF000_00F0

// ---- shared RAM (Step 14): 1 KB the three cores share, through the arbiter ----
`define ADDR_SHARED        32'hF000_1000   // word accesses only (lw / sw)
`define MEM_SHARED_BYTES   1024

// ---- lane bases ----
`define ADDR_LANE_L        32'hF000_0100
`define ADDR_LANE_M        32'hF000_0200
`define ADDR_LANE_H        32'hF000_0300
`define ADDR_PERF          32'hF000_0F00

// ---- register offsets ----
// UART
`define UART_TX_OFF        8'h00   // W: byte to send
`define UART_STATUS_OFF    8'h04   // R: bit0 TX queue full, bit1 rx byte waiting, bit2 TX idle, bit3 rx overrun
`define UART_RX_OFF        8'h08   // R: received byte (clears bit1 and bit3)
// cycle counter
`define CYCLE_LO_OFF       8'h00   // R: count[31:0]   W: any value clears
`define CYCLE_HI_OFF       8'h04   // R: count[63:32]  (latched when LO is read)
`define CYCLE_TIN_OFF      8'h08   // R: time stamp of last message in
`define CYCLE_TOUT_OFF     8'h0C   // R: time stamp of last decision out
// feed control
`define FEED_START_OFF     8'h00   // W: bit0 1 = start from message 0, 0 = stop
`define FEED_COUNT_OFF     8'h04   // RW: number of messages to play (max 1024)
`define FEED_STATUS_OFF    8'h08   // R: bit0 running, bit1 done, [15:8] reserved-type msgs dropped, [31:16] bad checksums
// classifier: which lane each stock goes to (on the bus since Step 13)
`define CLS_LO_OFF         8'h00   // RW: classes of symbols 0-15, 2 bits each (symbol s at [2s+1:2s])
`define CLS_HI_OFF         8'h04   // RW: classes of symbols 16-31 (symbol s at [2(s-16)+1:2(s-16)])
`define CLS_IGN_OFF        8'h08   // R: messages dropped because their stock's class is "ignore"
`define CLASS_L            2'd0    // class codes in the table
`define CLASS_M            2'd1
`define CLASS_H            2'd2
`define CLASS_IGNORE       2'd3    // every symbol after reset
// system
`define SYS_EXIT_OFF       8'h00   // W: simulation ends, value = exit code
`define SYS_ID_OFF         8'h04   // R: 0x48465433 ("HFT3")
`define SYS_CORE_ID_OFF    8'h08   // R: which core reads it: 0 L, 1 M, 2 H (Step 15)
// mailbox (Step 15): one 32-bit slot per (sender, receiver) pair, so two cores never collide
`define MB_L_OFF           8'h00   // W: send to core L.  R: the last message core L sent to me
`define MB_M_OFF           8'h04   // W: send to core M.  R: ... from core M
`define MB_H_OFF           8'h08   // W: send to core H.  R: ... from core H
`define MB_STATUS_OFF      8'h0C   // R: bit k = a new message from core k waits (reading it clears the bit),
                                   //    bit3 = KILL.  W: bit0 = 1 sets KILL (until reset): every lane
                                   //    ignores SIGNAL writes from then on
// lane (same layout for L, M, H; all three exist since Step 13)
`define LANE_STATUS_OFF    8'h00   // R: bit0 book changed since the last STATUS read (reading clears it),
                                   //    [15:8] bid levels in use, [23:16] ask levels in use
`define LANE_BID_OFF       8'h04   // R: best bid price (0 if no bids)
`define LANE_ASK_OFF       8'h08   // R: best ask price (0 if no asks)
`define LANE_DEPTH_OFF     8'h0C   // R: [15:0] best bid qty, [31:16] best ask qty
`define LANE_IND_OFF       8'h10   // lane L (Step 19): R [24:0] EMA of (bid+ask) x 256, [28:25] k, [31] valid;
                                   //   W [3:0] k. Lane M (Step 20): R [24:0] slope of the last 16 prices
                                   //   (signed), [29:25] prices in the history, [30] busy, [31] valid.
                                   //   Lane H (Step 21): R [15:0] last price step, [19:16] cool-down left,
                                   //   [27:20] jumps (up to 255), [31] cooling (decisions ignored);
                                   //   W [15:0] jump threshold T, [19:16] cool-down N
`define MOM_N              16      // prices in lane M's history
`define MOM_LATENCY        17      // edges from a new price to its slope
`define JUMP_T_RESET       16'd40  // lane H's jump threshold after reset (on bid + ask)
`define JUMP_N_RESET       4'd0    // lane H's cool-down after reset: 0 = jumps counted, nothing blocked
`define EMA_K_RESET        4'd3    // lane L's EMA k after reset
`define EMA_FRAC           8       // fraction bits of the EMA
`define LANE_LAST_OFF      8'h14   // R: price of the last trade of this lane's stock
`define LANE_LEVEL_OFF     8'h18   // W: [8] side (0 bid, 1 ask), [4:0] level; R: [15:0] price, [31:16] qty of it
`define LANE_CNT_OFF       8'h1C   // R: [15:0] overflow (full book), [31:16] missing price (cancel/trade not found)
`define LANE_CFG_OFF       8'h20   // RW: [4:0] the stock (symbol) this lane follows
`define LANE_TIN_OFF       8'h24   // R: cycle counter [31:0] when this lane's book last changed
`define LANE_TOUT_OFF      8'h28   // R: cycle counter [31:0] when this lane's last decision was written
`define LANE_REJ_OFF       8'h2C   // R: rules the last rejected decision broke (Step 22): bit0 position,
                                   //    1 size, 2 band, 3 rate, 4 kill, 5 cooling
`define LANE_RISK_OFF      8'h30   // RW: [7:0] position limit; lane H also [15:8] max quantity,
                                   //     [31:16] price band (from the middle price); 0 = off
`define LANE_RATE_OFF      8'h34   // RW: lane H: [7:0] tokens, [31:16] cycles per token back; 0 = off
`define LANE_POS_OFF       8'h38   // R: [15:0] position (signed), [31:16] rejected decisions
`define LANE_L_DEPTH       16      // price levels per side in lane L's book (Step 18)
`define LANE_M_DEPTH       8       // ... lane M's
`define LANE_H_DEPTH       4       // ... lane H's
`define BOOK_MAX_DEPTH     16      // the deepest lane; LEVEL reads 0 past a lane's depth
`define LANE_SIGNAL_OFF    8'h3C   // W: decision [1:0] 1 buy 2 sell, [7:2] 0, [15:8] qty (0 = 1), [31:16] price
                                   //    (0 = best); through the risk checks, stamps TOUT; R: last accepted
`define LANE_IRQ_OFF       8'h40   // lane H only (Step 28): the interrupt latch to core H's 3-stage core.
                                   //    R: bit0 pending (a jump since the last clear), bit1 enable;
                                   //    W: bit1 enable, bit0 = 1 clears pending. Line = pending & enable.
                                   //    0 / 0 after reset (lanes L / M: reads 0)
`define LANE_IRQT_OFF      8'h44   // lane H only (Step 28): R core H's cycle counter [31:0] on the
                                   //    last jump (its book change's TIN): reaction = now - IRQ_T
`define SEG_LO_OFF         8'h00   // + 8 x page (0..7): RW digits 3..0 of that page ([7:0] = digit 0, the rightmost)
`define SEG_HI_OFF         8'h04   // + 8 x page: RW digits 7..4 ([31:24] = digit 7, the leftmost).
                                   //    A digit byte: bit0..6 segments a..g, bit7 the dot, 1 = lit.
                                   //    The board shows page SW[2:0]. Word stores only.
`define SEG_PAGES          8
`define IRQ_PENDING        32'h1
`define IRQ_ENABLE         32'h2

`define SYS_ID_VALUE       32'h4846_5433

`endif
