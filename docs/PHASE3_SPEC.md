# Phase 3 spec: custom instructions and radix-4 divider

Status: **AGREED** (final). Bharat and Bhavya write their names in the last section.
Section 9 (core H's 3-stage core and the interrupt, Step 28) was added afterwards.
The Python model (ISS) and the RTL follow this file (checked in simulation; Vivado timing
and the board still to be checked).
If the code and this file ever disagree, this file wins and the code gets fixed.

Starting point: commit `28263eb`, tag `phase2-board`.

## 1. Where the instructions live

| Core | Opcode | Name in the RISC-V spec | Instructions |
|------|--------|-------------------------|--------------|
| L    | `0x0B` | custom-0                | `ema.upd`, `ema.rd` |
| M    | `0x2B` | custom-1                | `mac.clr`, `mac`, `mac.rd` |
| H    | none   | -                       | none (Step 28 gives core H a different core instead, section 9) |

- Every instruction uses the normal R-type layout:
  `funct7[31:25] rs2[24:20] rs1[19:15] funct3[14:12] rd[11:7] opcode[6:0]`.
- `funct7` is always `0000000`.
- Today `Control.v` turns any unknown opcode into a NOP. That stays true for a core
  that does not have the unit (for example `ema.upd` running on core M does nothing).
- Any other `funct3` / `funct7` value under these two opcodes is reserved: the RTL
  treats it as a NOP and the ISS stops with an "illegal instruction" error, so a test
  catches it.

## 2. Lane L (core L): EMA

Core L gets one new 32-bit register, `avg`. It is not a CSR and has no address.
It is 0 after reset.

| Instruction | funct3 | Fields used | What it does |
|-------------|--------|-------------|--------------|
| `ema.upd rd, rs1, rs2` | `000` | rd, rs1, rs2 | `avg = avg + ((rs1 - avg) >>> k)` with `k = rs2[3:0]`; then `rd = avg` (the new value) |
| `ema.rd rd`            | `001` | rd (rs1 = rs2 = x0) | `rd = avg` |

Arithmetic rules:
- `rs1 - avg` is a 32-bit subtraction (wraps around, no trap).
- `>>>` is an arithmetic (signed) right shift, so a negative step stays negative.
  The bits shifted out are dropped (no rounding).
- The add wraps around too. With real inputs (`(bid + ask) << 8`, 25 bits) it never overflows.
- `k` uses only `rs2[3:0]` (0 to 15). The other bits of `rs2` are ignored.
- First sample: run `ema.upd` once with `k = 0`. That sets `avg = rs1` exactly,
  which matches what `ema_unit` does with its first value.

Reference model: `model/ema_model.py`, function `ema_step()`, for the same input
`x = (bid + ask) << 8` once `valid` is set.

Example encodings (checked with GCC 13.2):

| Assembly | `.insn` form | Hex |
|----------|--------------|-----|
| `ema.upd a0, a1, a2` | `.insn r 0x0B, 0, 0, a0, a1, a2` | `0x00C5850B` |
| `ema.rd a0`          | `.insn r 0x0B, 1, 0, a0, x0, x0` | `0x0000150B` |

## 3. Lane M (core M): multiply-accumulate (MAC)

Core M gets one new 32-bit register, `acc`. It is 0 after reset.

| Instruction | funct3 | Fields used | What it does |
|-------------|--------|-------------|--------------|
| `mac.clr`         | `000` | none (rd = rs1 = rs2 = x0) | `acc = 0` |
| `mac rs1, rs2`    | `001` | rs1, rs2 (rd = x0) | `acc = acc + (rs1 * rs2)` using the low 32 bits of the product |
| `mac.rd rd`       | `010` | rd (rs1 = rs2 = x0) | `rd = acc` |

Arithmetic rules:
- The product is the same as `mul` (low 32 bits). Low 32 bits are the same for signed
  and unsigned, so no sign choice is needed.
- The add wraps around (no trap, no saturation).
- So the C reference is simply `acc = acc + a * b;` with 32-bit unsigned variables.

Example encodings:

| Assembly | `.insn` form | Hex |
|----------|--------------|-----|
| `mac.clr`      | `.insn r 0x2B, 0, 0, x0, x0, x0` | `0x0000002B` |
| `mac a1, a2`   | `.insn r 0x2B, 1, 0, x0, a1, a2` | `0x00C5902B` |
| `mac.rd a0`    | `.insn r 0x2B, 2, 0, a0, x0, x0` | `0x0000252B` |

## 4. Rules for all custom instructions

1. **Cost:** no extra cycles. They take one slot in the pipeline like an `add`. The ISS
   timing formula does not change for them.
2. **Result forwarding:** a result written to `rd` is forwarded like any ALU result. An
   instruction right after it that reads that register gets the new value.
3. **State order:** the instructions act in program order. For example, `mac.rd` right
   after `mac` must see the new `acc`, and `ema.rd` right after `ema.upd` must see the new `avg`.
4. **Freeze:** when the pipeline is frozen (divide, MMIO load, arbiter wait), `avg` / `acc`
   must update exactly once per instruction, never twice.
5. **Flush:** an instruction that is flushed (wrong path after a taken branch or jump) must
   not change `avg` / `acc`.
6. **Writes to x0:** `rd = x0` is allowed and simply drops the result (the state still updates).
7. **No memory or MMIO access:** these instructions never raise `mmio_req`.
8. **How it is built is Bharat's choice**, as long as rules 1-7 hold. Note for MAC: the
   multiplier is already on the slowest timing path (WNS +0.144 ns), so the add into `acc`
   may need to happen one stage later. That is allowed only if rule 3 still holds.

## 5. Software

- No compiler change. C code uses GCC's `.insn` directive inside inline assembly.
- The helpers go in a new header `sw/lib/custom.h` (Bhavya), for example
  `ema_upd(x, k)`, `ema_rd()`, `mac_clr()`, `mac(a, b)`, `mac_rd()`.
- Old-style C only (no new language features).

## 6. ISS changes (Bhavya)

- `ISS(...)` gets per-core options: `ema=False`, `mac=False`, `div_penalty=33`.
- With `ema=True`, opcode `0x0B` runs section 2. With `mac=True`, opcode `0x2B` runs section 3.
- Without the option, the custom opcode is an "illegal instruction" error (see section 1).
- `model/multi_iss.py` (`TriCore`) passes the right options for cores L, M and H.
- `model/rv32_asm.py` gets small encoders for the five instructions.

## 7. Radix-4 divider for core M (stretch goal)

- New module in `rtl/muldiv/`. Its ports are **exactly** the same as today's `div_unit`
  (`start`, `ack`, `op`, `dividend`, `divisor`, `running`, `done`, `result`), so it can be
  swapped in.
- Results must follow the RISC-V rules, the same as today's divider:

| Case | DIV / DIVU result | REM / REMU result |
|------|-------------------|-------------------|
| divide by 0 | all ones (`0xFFFFFFFF`) | the dividend |
| `DIV`: `0x80000000 / -1` (overflow) | `0x80000000` | 0 |
| normal | rounded toward 0 | has the same sign as the dividend |

- Cycle count: must be the same for every input. "About 17 cycles" was the target.
  **Measured in simulation (`div_r4` test): done comes 17 cycles after start for every
  divide, so a divide sits in EX for 18 cycles (radix-2: 34).** The ISS `div_penalty` for
  core M is 17 (radix-2: 33).
- The module is `rtl/core/Div_R4.v` (module `div_r4`), next to `Div_Unit.v`, so the existing
  scripts (`run_tests.py`, `build_board.tcl`) pick it up with the other core files.

## 8. Tests that must pass before a feature counts as done

| Feature | Tests |
|---------|-------|
| `ema.upd` / `ema.rd` | k = 0, 1, 15; positive and negative step; first sample with k = 0; `ema.rd` right after `ema.upd`; source register loaded by the instruction just before (load-use); freeze in the middle; flushed `ema.upd` after a taken branch; rd = x0; 20,000 random cases vs `ema_step()` |
| `mac.clr` / `mac` / `mac.rd` | 0, 1, -1, `0x80000000`, `0x7FFFFFFF` as inputs; three `mac` in a row then `mac.rd`; `mac.rd` right after `mac`; freeze in the middle; flushed `mac`; C slope using `mac` = `mom_model.slope_of()` on 1,000 windows |
| Radix-4 divider | all existing `tb_div_unit` cases; the cases in the table above; 100,000 random pairs vs Python; cycle count printed and constant |
| Everything | the old 51 tests still pass with all new options off |

Every new core test compares the core with the ISS register by register and cycle by
cycle, the same way `tb_core.v` does today.

## 9. Core H: the 3-stage core with an interrupt (Step 28)

Optional stretch goal, done in simulation. It sits behind one switch, `hft_soc.v`
parameter `CORE_H_KIND`: **0** (the default) builds exactly the system of Step 27, **1**
builds core H as the 3-stage core below. Cores L and M never change.

### 9.1 The core (`rtl/core3/`)

Built from our Lab 5B 3-stage pipeline. Top level `RISCV_CPU3.v`, same ports as
`RISCV_CPU.v` plus `irq`.

| Stage | File | What happens there |
|-------|------|--------------------|
| FD | `c3_fd.v` | fetch (the I-BRAM gets the next PC one edge early) + decode; the interrupt is taken here |
| EX | `c3_ex.v`, `core3_rf.v`, `core3_md.v`, `core3_csr.v` | register read (forwarded from WB), ALU, branch / jump / mret, mul / div, CSR instructions; load / store address to the D-BRAM |
| WB | `c3_wb.v` | D-BRAM / MMIO access, load formatting, register write |

- Full RV32IM, the same as the 5-stage core (no `ema.*` / `mac.*`: they are NOPs).
- No stalls between instructions: a result (also a loaded value) is forwarded from
  WB straight into EX.
- One freeze for everything that waits (MMIO read, divide, arbiter): the same rule
  as the 5-stage core.
- `ecall` / `ebreak` do nothing (NOPs).

Timing model (`model/rv32im_iss.py`, `ISS(core3=True)`; checked to the exact cycle
on every test program):

    cycles = instructions + 1 x (taken branches + JAL + JALR + mret + interrupts)
             + 1 x (MMIO reads) + 33 x (divides) + 2

The 5-stage core pays 2 per taken branch and 3 at the end. Other timing numbers
(`TIMING_CORE3` in the ISS): a load samples its MMIO register 2 edges after it
enters EX, a store writes 3 edges after; the cycle counter read is 1 cycle "late",
a clear 3.

### 9.2 CSRs

| CSR | Address | What |
|-----|---------|------|
| `mstatus` | `0x300` | bit 3 MIE (interrupts on), bit 7 MPIE (MIE before the interrupt); the other bits read back what was written |
| `mie` | `0x304` | bit 11 MEIE (the external interrupt on) |
| `mtvec` | `0x305` | handler address (the low 2 bits are ignored: direct mode only) |
| `mscratch` | `0x340` | free for the handler |
| `mepc` | `0x341` | where to go back to |
| `mcause` | `0x342` | `0x8000000B` (machine external interrupt) after an interrupt |
| `mip` | `0x344` | read only: bit 11 = the interrupt line right now |
| `cycle` / `mcycle`, `instret` / `minstret` | `0xC00` / `0xB00`, `0xC02` / `0xB02` | low 32 bits of the counters, read only |

Any other CSR reads 0 and ignores writes.

All `csrrw / csrrs / csrrc` and their `i` forms. `csrrs / csrrc` with `rs1 = x0`
(or `zimm = 0`) only read.

### 9.3 The interrupt

Lane H's jump detector (`rtl/lanes/jump_unit.v`) has a new output, `jumped`: 1 in the
cycle whose edge records a jump. It sets a latch in `market_regs.v`:

| Register | Address | Read | Write |
|----------|---------|------|-------|
| `IRQ` | `0xF000_0340` (lane H + `0x40`) | bit 0 pending, bit 1 enable | bit 1 = enable; bit 0 = 1 clears pending (0 leaves it) |
| `IRQ_T` | `0xF000_0344` (lane H + `0x44`) | core H's cycle counter at the last jump (= lane H's TIN of that book change) | - |

- The line to core H is `pending AND enable`. Both are 0 after reset.
- A jump sets pending even while disabled.
- A jump on the same edge as a clear wins (pending stays 1): no jump is lost.
- START and CFG don't touch the latch. A jump on the very edge lane H's book is
  emptied is not a jump (the detector is emptied too).
- Lanes L and M have no `IRQ` / `IRQ_T` (read 0, writes ignored). Only core H (or
  core L once core H has finished) can write it.

Core H takes the interrupt in FD, in a cycle that is not frozen, when all of these hold:
`irq`, `mstatus.MIE`, `mie.MEIE`, the instruction in EX is not a CSR instruction (so
a `csrci mstatus, 8` takes effect before the very next instruction), and EX is not
taking a branch / jump / mret (the FD instruction is on the wrong path then).

Then, on that edge: `mepc` = the FD instruction's address (it runs after `mret`),
`mcause = 0x8000000B`, `MPIE = MIE`, `MIE = 0`, the FD instruction becomes a bubble
and the next fetch is `mtvec`. Cost: 1 cycle, like a taken branch.

`mret` (in EX): `MIE = MPIE`, `MPIE = 1`, jump to `mepc`. Cost: 1 cycle.

### 9.4 Software

- `sw/lib/hal.h`: `irq_latch(enable)`, `irq_ack()`, `irq_status()`, `irq_time()`,
  `irq_handler_set(fn)`, `irq_core_on()`, `irq_core_off()`.
- A handler is a normal C function with `__attribute__((interrupt("machine")))`: GCC
  saves what it uses and ends it with `mret`. It must call `irq_ack()`, or the same
  jump interrupts again straight away.
- `sw/programs/lane_demo3`: lane H's reaction to price jumps, polling against the
  interrupt, on the same feed. Model and simulation: polling sees 3 jumps with 2
  reactions (two jumps landed in one work unit), latency 16 to 58 cycles, average 37;
  the interrupt reacts to all 3 in 12 cycles each, 3.08x faster on average.

### 9.5 Tests

| Test | What it proves |
|------|----------------|
| `py_iss` (section 10), `py_irq_model` | the timing model, mret, the CSRs, when the interrupt is taken and when not; the latch model, also inside the market model |
| `core3` | 25 programs (14 directed, 10 random, smoke) on the 3-stage core vs the ISS: registers, memory, MMIO writes, exact cycles |
| `core3_freeze` | all of them again with 30% random freezes: same results |
| `core3_irq` | 8 programs with a handler and jumps on chosen edges: on a taken branch, on the wrong-path instruction, during a divide, during an MMIO stall, with MIE = 0, with MEIE = 0, MPIE cleared before mret, back to back, next to CSR instructions |
| `jump_unit` (J4), `market_regs` (M12) | the `jumped` pulse on every one of 30,000 edges; the latch, `IRQ_T`, clear vs jump, ownership |
| `soc_h3` | the whole system with `CORE_H_KIND = 1` running `lane_demo3`: every core's text = the three-core model, byte for byte |

## 10. Sign-off

- Bharat: ______ (date ______)
- Bhavya: ______ (date ______)

Decisions taken:
- [x] `k` comes from `rs2[3:0]`, so the program can change it at run time (section 2).
- [x] `acc` is 32 bits and wraps, the same as `mul` and plain C (section 3).
