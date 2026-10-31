# The design

This is what we're building and why, in one place. For what is actually built so far
(step by step) see `docs/Implementation_Notes.pdf`; for the exact numbers and rules
the team works from, `docs/PROJECT_FACTS.md`.

## The idea

A trading machine on one FPGA board (Digilent Nexys A7-100T, Artix-7).

Market messages come in. Hardware keeps an order book per stock (the best prices
people are offering to buy and sell at). Small RISC-V processors look at the books
and decide whether to buy or sell. A risk check can veto the decision before it
goes out.

The point we care about most: **the time from a message coming in to a decision
going out is fixed and known in advance**, to the clock cycle. No caches, no branch
prediction, no floating point, nothing whose timing depends on what happened before.
We can work out the latency on paper and then show the board takes exactly that long.

Everything runs on one 50 MHz clock (the board's 100 MHz divided by 2), so one
cycle is 20 ns.

## The pieces

```
              market feed (UART or feed memory)
                         |
                   message parser          64-bit messages, checksum checked
                         |
                    classifier             which lane does this stock belong to?
               /         |         \
          lane L       lane M      lane H  (each: a small queue + its own order book
        (calm)       (trending)   (jumpy)   + its own strategy hardware + its own core)
               \         |         /
            risk checks, mailbox, output merger
                         |
                   UART out, LEDs
```

### Messages

Every market message is one 64-bit word:

| Bits | Field | Meaning |
|---|---|---|
| 63:62 | type | 00 add an order, 01 cancel, 10 trade, 11 reserved |
| 61 | side | 0 bid (buy), 1 ask (sell) |
| 60:56 | symbol | which stock, 0-31 |
| 55:40 | order id | 0-65535 |
| 39:24 | price | in ticks (whole numbers, no decimals) |
| 23:8 | quantity | |
| 7:0 | checksum | XOR of the other 7 bytes |

The master copy of this layout is `rtl/include/msg_format.vh`; C and Python copies
are generated from it.

For the demo, the feed is stored in a block RAM on the chip (1024 messages, loaded with
the bitstream). The feed unit plays it into the order book at up to one message per
cycle. Its parser checks every message first: a wrong checksum or the reserved type is
dropped and counted, so the order book never sees a broken message.

### The order book

An order book keeps, for one stock, the best price levels on each side: for each
price, how much is waiting to be bought (bids, highest price first) or sold (asks,
lowest price first). Our book keeps price levels, not single orders: in our feed a
cancel or a trade names a side and a price and takes quantity away there, so the
order id isn't needed. A side holds DEPTH levels (8 in Phase 0; 16 / 8 / 4 for the
three lanes later). When a full side gets a better price, its worst level falls out.
Every message is applied in exactly one clock cycle, wherever its price lands, so the
book never slows the feed down and the time from message to updated book is fixed.

### The core and the book

The core sees the feed and the book as registers (memory-mapped I/O): it starts the
feed, picks the stock, reads the best bid and ask (or any level), and writes its
decision (buy or sell) to a SIGNAL register. A status bit tells it the book has
changed since it last looked. The hardware stamps two times with the cycle counter:
when the book last changed, and when a decision was written. The difference is the
time from market data to decision, measured on the chip itself. In the Phase 0 demo
(`sw/programs/book_demo`) it is 16 to 31 cycles, 0.3 to 0.6 microseconds at 50 MHz. Each of the
three lanes has the same registers and its own time stamps (since Step 13).

### The three lanes

Stocks are split by symbol, never by price, because one stock's order book has to
stay in one place. At start-up a table says which lane each of the 32 symbols goes to
(or that it's ignored). The table isn't changed while running: moving a live order
book from one lane to another would be slow and easy to get wrong.

Each lane is tuned for a different kind of stock:

| | Lane L (low volatility) | Lane M (mid volatility) | Lane H (high volatility) |
|---|---|---|---|
| Strategy | mean reversion: buy/sell when the price moves away from its average | momentum: follow the trend of the last 16 prices | only trade when the spread is wide; after a big jump, cool down |
| Order book depth | 16 price levels per side | 8 | 4 (in place since Step 18) |
| Special hardware | EMA unit (running average, 1 cycle) | history buffer + multiply-accumulate unit + slope calculator (~16 cycles) | price-jump detector that interrupts the core |
| Risk | position limit | position limit | 5 rules in 1 cycle: position, order size, price band, rate limit, kill switch |
| Core | 5-stage RV32IM | 5-stage RV32IM | 3-stage RV32IM with interrupts (planned; 5-stage until then) |
| Custom instructions | `ema.upd`, `ema.rd` (built) | `mac.clr`, `mac`, `mac.rd` (built) | `mret` + the interrupt registers (planned) |
| Divider | standard (34 cycles) | faster radix-4 (18 cycles, built) | standard (34 cycles) |

Why lane H gets a shorter pipeline: its code is short and full of branches, and a
3-stage pipeline loses fewer cycles on every taken branch and every interrupt.
Lanes L and M run mostly straight-line maths, where that saving is small. We'll back
this up with measured cycle counts and clock speeds.

Each core has its own program memory and its own data memory, so its normal loads and
stores never wait for another core and its timing stays a formula. Shared between the
lanes: a small shared memory for passing data (1 KB at 0xF000_1000), behind a 3-way
arbiter (the core waiting longest first, then H, L, M; a core that loses waits one
cycle and asks again, never more than 2 cycles in a row), a mailbox between the
cores with a "kill" broadcast, cycle counters per lane, and one output merger that
sends what the cores print over the UART, whole lines at a time, each tagged with its
lane.

Each core uses its own lane's registers; core L also starts the feed and sets the
class table, and may use another lane once that lane's core has finished. So no two
cores ever touch the same register, and nothing on the market has to wait. Each core
has its own cycle counter, and its lane's time stamps use it. The three cores' text
goes out on one UART in whole pieces: "L: ", "M: " or "H: " in front, so a reader (or
`scripts/board_check.py`) can always tell who said what.

Since Step 19 lane L has its EMA in hardware: every time its book changes, the unit
updates a running average of bid + ask in one clock cycle (`avg += (x - avg) >> k`, with
8 fraction bits), and core L just reads it from the lane's IND register. The core no
longer spends cycles on the average; it only compares.

Since Step 20 lane M keeps the last 16 values of bid + ask in hardware and, after
each new one, works out their slope with one multiplier used 16 times (17 clock
cycles): sum of (2i - 15) x price[i], oldest first. Positive means rising. A new
price in the middle starts it again, so the slope always belongs to one window.
Core M reads it from the lane's IND register.

Since Step 21 lane H watches its own book for jumps: when bid + ask moves by more
than a threshold T from one change to the next, the hardware counts a jump and, for
the next N book changes, ignores lane H's decisions (like KILL, but for one lane and
only for a while). The rule is enforced by the hardware, so it holds even when core H
is slow or wrong. After reset N is 0 (jumps are counted, nothing is blocked), so older
programs are unchanged; a program turns the cool-down on by writing T and N to IND.

Since Step 22 a decision is an order: side, quantity and price (writing just 1 or 2
is still one share at the best price). Every order goes through its lane's risk checks
in the same clock cycle as the write: a position limit on every lane, and on lane H
also a maximum order size, a price band around the middle price and a rate limit (a
token bucket). The mailbox KILL and lane H's cool-down are rules there too. A rejected
order isn't stored and doesn't stamp TOUT; the lane counts it and remembers which rules
it broke. All limits are off after reset.

`sw/programs/lane_demo2` (Step 23) shows what the lane hardware buys: it plays the same
feed twice, first with the strategies in C and then on the lane units with the risk
checks. Average cycles from a book change to the decision: lane L 63 -> 44, lane M
152 -> 48 (the slope no longer costs the core 8 multiplies and a loop), lane H 66 -> 51.
Each core also gets to more of its book's changes (L 16 -> 20, M 15 -> 20, H 14 -> 17).

In Phase 1 (Step 16) the three cores are still the same and the strategies are plain
C (`sw/programs/lane_demo`): lane L keeps a running average with shifts, lane M works
out the slope of its last 8 prices with multiplies, lane H looks at the spread and sits
out a few book changes after a jump. Each lane keeps a position and never goes past
4 either way. The numbers this prints (how many book changes each core saw, how many
cycles from a book change to the decision) are the "before" numbers for the lane
hardware of the later phases.

In Phase 1 each lane follows one stock: the class table may send several stocks to a
lane, but its order book keeps the one it was told to follow. When a lane's queue is
full, the feed waits rather than drop a message, because a lost cancel or trade would
leave that lane's book wrong.

### The processor

A 5-stage RV32IM RISC-V pipeline (fetch, decode, execute, memory, write-back),
written in plain Verilog-2001. It runs C programs built with a normal RISC-V GCC.
Program and data each sit in a 16 KB block RAM, read in exactly 1 cycle. Talking to
the hardware (UART, counters, order books, lanes) is done with loads and stores to
addresses starting with `0xF` (memory-mapped I/O). The full address list is in
`rtl/include/mmio_map.vh`.

Because there is nothing in it whose timing depends on history, the number of cycles
any program takes is a simple formula of what it executes:

    cycles = instructions + 2 x (taken branches and jumps) + 1 x (I/O reads)
             + 33 x (divides) + 3

The tests check this formula to the cycle on every test program.

Core H can instead be a 3-stage pipeline (Step 28, `CORE_H_KIND = 1` in `hft_soc.v`,
`rtl/core3/`): fetch + decode, execute, memory + write-back. A taken branch then costs 1
cycle instead of 2, and lane H's jump detector can interrupt it, so core H doesn't have to
keep checking for jumps. Its formula:

    cycles = instructions + 1 x (taken branches, jumps, mret, interrupts) + 1 x (I/O reads)
             + 33 x (divides) + 2

## The plan, in phases

Each phase ends with something that works. If we run out of time, we show the last
finished phase.

| Phase | What gets added | What works at the end |
|---|---|---|
| 0. Base | one cleaned-up core, divider, message parser, one order book | one core trading one stock |
| 1. Three lanes, same parts | classifier, dispatcher, 3 queues, 3 order books, 3 copies of the core, arbiter, mailbox, output merger | three lanes running side by side |
| 2. Lane hardware | EMA unit (L), history + MAC + momentum (M), jump detector + extended risk (H), book depths 16/8/4 | three different hardware strategies |
| 3. Core specialisation | custom instructions in cores L and M, radix-4 divider in M, 3-stage core with interrupts in H | three different cores |
| 4. Measure and demo | performance counters, per-lane latency, live feed over the UART if time allows, final test run | numbers and a live demo |

If time gets short we drop, in this order: the live UART feed, the radix-4 divider,
interrupts (core H then polls instead). The interrupt was built (Step 28) but stays behind a
switch, so the default system is the one that ran on the board in Step 27.

Phase 0 is Steps 0-11, Phase 1 Steps 12-17, Phase 2 Steps 18-24 and Phase 3 Steps 25-28.
The README shows which ones are done. The exact rules for the Phase 3 instructions and divider
are in [`PHASE3_SPEC.md`](PHASE3_SPEC.md).

## Decisions and why

| Decision | Why |
|---|---|
| No floating point anywhere | prices are whole ticks; whole-number maths is exact and always takes the same time |
| No caches, no branch prediction | they make timing depend on history; we want latency you can work out on paper |
| No full C library | 16 KB of program memory; a small library of our own instead (`sw/lib/`) |
| Split lanes by symbol, not by price | one stock's book must stay in one place |
| Lane table fixed at start-up | moving a live order book between lanes is slow and error-prone |
| Everything checked against Python models | hardware is compared with an answer worked out independently, never with "looks right" |
| Everything checked on the board too | simulation can't see wrong pins, clocks or timing; the board compares its output with the model byte for byte |
