# Timing log (negative slack)

Every timing failure we hit goes here: what Vivado reported, why it happened, what we
changed, and what the numbers were afterwards. Newest entry at the bottom. One entry per
problem, updated as it moves from "found" to "fixed".

Clock: 50 MHz from the MMCM (`clk_mmcm`), so every register-to-register path gets 20 ns.
WNS = worst negative slack (setup). It must be >= 0. TNS = the sum over all failing endpoints.

---

## T1: load data -> ALU (multiplier) -> next address (both block RAMs)

**Status:** FIXED. 50 MHz met (WNS +0.269 ns, no failing paths)
**Found:** Step 6b, first Vivado build of `top_board` (board_check)

### What Vivado reported (`build/board/board_check/timing.rpt`)

| | |
|---|---|
| WNS | **-1.949 ns** |
| TNS | -153.091 ns, **145 failing endpoints** out of 6,340 |
| WHS (hold) | +0.072 ns (OK) |
| Resources | 8 RAMB36, 12 DSP48, 2,956 LUTs, 2,135 FFs, 0 latches |

All 10 worst paths start at the D-BRAM read port (`u_dmem/mem_reg_0/CLKBWRCLK`, load data)
and all go through the multiplier (2 x DSP48E1). They end in two places:

| End point | Worst slack | Path delay | Logic levels |
|---|---|---|---|
| `u_imem/rdata_reg_3/ADDRARDADDR[*]` (instruction BRAM address) | -1.949 ns | 21.014 ns | 22 (CARRY4 x7, DSP48E1 x2, LUT x13) |
| `u_dmem/hit_strb_reg[*]/R` (D-BRAM collision patch) | -1.904 ns | 21.213 ns | 23 (CARRY4 x7, DSP48E1 x2, LUT x14) |

Clock skew -0.085 ns, uncertainty 0.082 ns, BRAM clock-to-out 2.454 ns (no output register).
Logic is about half the delay, routing the other half.

### What the paths are

Worst path, cell by cell (from the report):

```
u_dmem/mem_reg_0 DOBDO            load data out of the D-BRAM (2.45 ns)
 -> ram_q / ldu_mem_in            collision patch mux, load unit
 -> MEM_Data -> forwarding mux     ALU_Result0_i_59 / _i_41 / _i_24 -> Src2
 -> ALU_Result0__9, __10           the MULTIPLIER, two cascaded DSP48E1
 -> 7 x CARRY4                     the multiplier's final add
 -> ALU result mux -> ALU_Result   ALU_Result[4]
 -> Zero_Flag (ALU_Result == 0)    -> BPU -> Branch_Taken
 -> Next_PC mux                    IF_PC[11]_i_1
 -> u_imem ADDRARDADDR             instruction BRAM address
```

Two places in the core used the **ALU output** where only something simple was needed:

1. **Branch decision.** `BPU` decided taken / not taken from `Zero_Flag = (ALU_Result == 0)`
   and `ALU_Result[0]`. `ALU_Result` comes out of a mux that also carries the multiplier, so
   the multiplier sat in the path load -> branch decision -> next PC -> instruction BRAM.
2. **Addresses.** The D-BRAM read address (`dmem_raddr`) and the JAL/JALR target (`EX_Target`)
   were `EX_ALU_Result`, again through the same mux. The D-BRAM address feeds the collision
   compare `wi == ri` -> `hit_strb`.

Timing analysis checks every path the wires allow, not only the ones a real instruction
uses (a branch never uses the multiplier, but the wire is there). This is the path we
expected in `PROJECT_FACTS.md` section 7 ("load data -> forward -> ALU -> BRAM address").

### The fix: take the multiplier out of these paths

**A. Branch comparator in `BPU.v`.** Compare the forwarded register values directly:

```verilog
wire eq  = (Src1_Data == Src2_Data);
wire lt  = ($signed(Src1_Data) < $signed(Src2_Data));
wire ltu = (Src1_Data < Src2_Data);
// BEQ eq, BNE !eq, BLT lt, BGE !lt, BLTU ltu, BGEU !ltu
```

`BPU` gets `Src1_Data` / `Src2_Data` instead of `Zero_Flag` / `ALU_Result[0]`. `Zero_Flag`
goes away.

**B. Address adder in `RISCV_CPU.v`:**

```verilog
assign EX_Addr    = Src1 + EX_Imm;            // rs1 + imm (loads, stores, JALR), PC + imm (JAL)
assign dmem_raddr = freeze ? MEM_ALU_Result : EX_Addr;
wire [31:0] EX_Target = EX_Branch ? PC_Plus_Imm : {EX_Addr[31:1], 1'b0};
// store byte strobes use EX_Addr[1:0] too
```

Cost: one 32-bit adder and three 32-bit comparators (roughly 150 LUTs). **No extra cycles**:
the timing formula and every cycle count stay exactly the same. The ALU still computes the
same values for the register write, so nothing else changes.

New worst paths should be: load data -> forwarding -> comparator / adder -> next PC or
address -> BRAM. That removes the two DSPs, the 7-CARRY4 multiplier add and the result mux
from them (roughly 8-9 ns).

Checked in simulation (A + B together): all 19 tests pass, including the exact cycle-count
check (C8) on every program. Mutation check: BGE using `lt` instead of `!lt`, BNE using `eq`,
signed compare made unsigned, JAL target from rs1 instead of PC: each one fails
core_directed / core_random.

### What might fail next

The path left with the multiplier in it: load data -> forwarding -> multiplier -> result mux
-> `MEM_ALU_Result` register. From the report, it's the worst path minus the branch/next-PC
part (about 4 LUT levels), so an estimate is about 17 ns (slack about +2.5 ns). Not
measured yet. If it fails, options in order:
1. stronger Vivado settings: `place_design -directive ExtraTimingOpt`,
   `phys_opt_design -directive AggressiveExplore` (no design change, same cycles);
2. make MUL take 2 cycles in EX (freeze for 1 cycle, like the MMIO stall); the timing
   formula gets a fixed `+1 x MUL` term, still exact;
3. register the BRAM output (adds a cycle to every load, the last choice).

### Result after the fix (Vivado 2025.2, same build script)

| | Before | After |
|---|---|---|
| WNS | -1.949 ns | **+0.269 ns** |
| TNS | -153.091 ns | **0.000 ns** |
| failing endpoints | 145 of 6,340 | **0** of 6,348 |
| WHS (hold) | +0.072 ns | +0.085 ns |
| LUTs / FFs | 2,956 / 2,135 | 2,891 / 2,138 |
| RAMB36 / DSP48 / latches | 8 / 12 / 0 | 8 / 12 / 0 |
| worst path | D-BRAM -> ... -> I-BRAM address | `u_dmem/mem_reg_3` -> `cpu/EX_MEM_inst/MEM_ALU_Result_reg[26]/D` |

The new worst path is the one predicted above: load data -> forwarding -> multiplier ->
result mux -> EX/MEM register. It now just fits (0.27 ns to spare). LUTs went *down* a little:
the comparator is smaller than the logic Vivado had built around the old zero flag.

**Margin is thin.** 0.27 ns is fine for this design, but adding logic near the core (Phase 1
arbiter on the D-BRAM, MMIO devices) can push this path over. Watch WNS after every build.
If it goes negative again, that's a new entry (T2). Options then, in order: stronger Vivado
directives; MUL takes 2 cycles (+1 x MUL in the timing formula); 40 MHz clock (25 ns,
cycle counts unchanged, MMCM divide 25 instead of 20, UART 347 clocks per bit).

---

## Step 11 check: the full system (feed unit + order book on the bus)

**Status:** OK, no new failure (no T2)
**Build:** Step 11, `build_board.tcl -tclargs book_demo`, Vivado 2025.2

| | Step 6b (after T1) | Step 11 (full Phase 0 system) |
|---|---|---|
| WNS | +0.269 ns | **+0.364 ns** |
| WHS (hold) | +0.085 ns | +0.144 ns |
| LUTs / FFs | 2,891 / 2,138 | 4,939 / 2,871 |
| RAMB36 / RAMB18 | 8 / 0 | 10 / 0 (the feed memory, 1024 x 64, is 2 RAMB36) |
| DSP48 / latches | 12 / 0 | 12 / 0 |
| worst path | `u_dmem/mem_reg_3` -> `MEM_ALU_Result_reg[26]/D` | `u_dmem/mem_reg_2` -> `MEM_ALU_Result_reg[3]/D` |

The worst path is still the core's own load -> forwarding -> multiplier -> EX/MEM register. The
new hardware (price compares in the book, the market register read mux) has more slack than
that, so adding it didn't hurt; the small gain is just a different placement. The margin is
still thin, so the T1 advice stands: watch WNS after every build in Phase 1.

---

## Step 17 check: three cores (end of Phase 1)

**Status:** OK, no new failure (no T2)
**Build:** Step 17, `build_board.tcl -tclargs lane_demo` / `tri_hello` / `book_demo`, Vivado 2025.2

| | Step 11 (1 core, Phase 0) | Step 17, 1 core (`book_demo`) | Step 17, 3 cores (`lane_demo`) |
|---|---|---|---|
| WNS | +0.364 ns | +0.176 ns | **+0.146 ns** |
| WHS (hold) | +0.144 ns | +0.078 ns | +0.060 ns |
| LUTs / FFs | 4,939 / 2,871 | 9,699 / 4,429 | 16,042 / 8,630 |
| RAMB36 / DSP48 / latches | 10 / 12 / 0 | 10 / 12 / 0 | 22 / 36 / 0 |
| worst path | `u_dmem/mem_reg_2` -> `MEM_ALU_Result_reg[3]/D` | `c[0].u_dmem/mem_reg_1` -> `c[0].cpu/EX_MEM_inst/MEM_ALU_Result_reg[25]/D` | the same |

The worst path is still core L's own load -> forwarding -> multiplier -> EX/MEM register, in all
three builds. The new Phase 1 logic (classifier and queues, three-port market registers, the
arbiter's freeze, the mailbox, the output merger) has more slack than that path. The margin went
down from +0.36 to +0.15 ns because the chip is fuller and the core's cells sit further apart, not
because of a new slow path. The `explore` build option was not needed.

**For Phase 2:** the margin is now 0.15 ns. New lane hardware should keep its own paths short (a
register between the lane unit and the bus read mux costs a cycle but no timing). If a build goes
negative: first `-tclargs <prog> explore`; then the T1 options (MUL in 2 cycles; 40 MHz).

---

## Step 24 check: the Phase 2 hardware (end of Phase 2)

**Status:** OK, no new failure
**Build:** Step 24, `build_board.tcl -tclargs lane_demo2` / `lane_demo` / `tri_hello`, Vivado 2025.2

| | Step 17, 3 cores (Phase 1) | Step 24, 3 cores (Phase 2) |
|---|---|---|
| WNS | +0.146 ns | **+0.144 ns** |
| WHS (hold) | +0.060 ns | +0.048 ns |
| LUTs / FFs | 16,042 / 8,630 | 18,422 / 9,592 |
| RAMB36 / DSP48 / latches | 22 / 36 / 0 | 22 / 37 / 0 |
| worst path | `c[0].u_dmem/mem_reg_1` -> `c[0].cpu/EX_MEM_inst/MEM_ALU_Result_reg[25]/D` | `c[2].u_dmem/mem_reg_3` -> `c[2].cpu/EX_MEM_inst/MEM_ALU_Result_reg[21]/D` |

The worst path is still a core's own load -> forwarding -> multiplier -> EX/MEM register, now in
core H instead of core L (a different placement). The Phase 2 hardware (EMA unit, slope unit with
its DSP, jump detector, risk checks) added about 2,400 LUTs and 1,000 flip-flops but no slower path.
The risk check on lane H was the one we watched (about 19 logic levels by estimate, from the SIGNAL
write data through the price band compare to the accept signal); it has more slack than the core's
path. Registering every lane unit's output (the Phase 2 rule) kept the units off the bus read mux's
path. The `explore` build option was not needed.

**For Phase 3:** the margin is still about 0.15 ns and it is the core's own path. Phase 3 changes the
cores, so that is where timing will move. The T1 options (MUL in 2 cycles; 40 MHz) still apply.

---

## Step 27 check: Phase 3 cores L and M

**Status:** OK, no new failure
**Build:** Step 27, `build_board.tcl -tclargs p3_bench` / `lane_demo2`, Vivado 2025.2

| | Step 24 (Phase 2) | Step 27 (Phase 3 cores) |
|---|---|---|
| WNS | +0.144 ns | **+0.172 ns** |
| WHS (hold) | +0.048 ns | +0.028 ns |

Full reports: `docs/results/phase3/<program>/timing.rpt` and `utilization.rpt`.

Two choices in the design kept the new instructions off the multiplier path: `mac` goes down the
pipe as a MUL and its product is added to the accumulator one stage later (in MEM), and the
custom result shares the divider's input of the EX result mux, so the multiplier's result goes
through no more mux levels than before. The small gain over Step 24 is placement noise, not a
faster design. The margin is still thin: check WNS after every build in Step 28 and Phase 4.
