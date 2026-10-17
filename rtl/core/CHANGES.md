# rtl/core: notes and changes

The processor is a 5-stage RV32IM pipeline. Top module: `RISCV_CPU` in `RISCV_CPU.v`.

## Removed in Step 1

| File | Why |
|---|---|
| `Zbb_Unit.v` | Not used by `RISCV_CPU`, and it doesn't even compile (uses `ALU_CTRL_CLZ` etc. that `SYSTEM_DEF.vh` never defines) |
| `RAS_Unit.v` | Not used by `RISCV_CPU` |
| caches, AES, bloom filter, fuzzy search, 7-seg, old top level, old MMIO | Not part of the HFT design. Our own memory (Step 2) and MMIO decoder (Step 6) replace them |

`Div_Unit.v` is not connected yet either, but we keep it because Step 5 wires it in.
The FPU, branch predictor and accelerator CSR counters went in Step 3 (below).

## Bugs found by tb_core and fixed (Step 1)

Both are in `RISCV_CPU.v` and marked with `FIX (HFT Step 1)` comments.

1. **D-BRAM load right after an MMIO access got the wrong data.**
   The mux in front of the load unit used `mmio_en_r <= mmio_en`. An MMIO load stays
   in the MEM stage for 2 cycles (1 stall cycle), so `mmio_en_r` was still 1 in the
   cycle after it, and a normal load behind it got the MMIO data. Same thing after an
   MMIO *store*. In C this garbled the UART text of the smoke program, because
   printing does an MMIO access and then loads the next character.
   Fix: `mmio_en_r <= mmio_stall`, so the registered MMIO data is used only by the
   load it belongs to.
   Found by: `directed/mmio` (x6, x9), and it also broke most `random` programs and `smoke`.

2. **JALR didn't clear bit 0 of its target.**
   The spec says the target is `(rs1 + imm) & ~1`. The core jumped to the raw sum, so an
   odd target made the PC odd and every later return address came out 1 too big.
   GCC never makes odd targets, so C code didn't hit it, but hand-written assembly can.
   Fix: `EX_Target = {EX_ALU_Result[31:1], 1'b0}` used for the PC.
   Found by: `directed/jal_jalr` (x9, x12).

## Step 2: caches out, block RAM in, one freeze signal

The core used to sit behind an instruction cache and a data cache. Cache misses
take a different number of cycles each time, which is exactly what a trading
engine can't have. Now it runs straight from two block RAMs (`rtl/mem/`), and
every fetch and every load takes the same time, always.

Changes in `RISCV_CPU.v`:

| What | Before | Now |
|---|---|---|
| Fetch address | `imem_addr = PC` (memory had to answer in the same cycle) | `imem_raddr = Next_PC`: the BRAM registers it together with the PC, so its output is the instruction at the PC |
| Load address | MEM-stage address only | new `dmem_raddr`: the EX-stage address (load data is ready when the load reaches MEM), or the MEM-stage address while frozen so the data stays valid |
| Stall inputs | `icache_stall`, `dcache_stall`, `icache_miss_pulse`, `dcache_miss_pulse`, `uart_tx_stall` | one `ext_freeze` input (the divider will use it in Step 5) |
| Freeze | `cache_stall` = cache stalls + MMIO read stall + UART stall | `freeze` = MMIO read stall + `ext_freeze`, also brought out as an output |
| Writes during a freeze | `dmem_we` / `mmio_wen` stayed high while frozen (a frozen UART write would send the byte many times) | both are 0 while frozen, so each store happens exactly once |

`rtl/mem/dmem_bram.v` also handles a store and a load of the same word on the same
clock edge: block RAM doesn't promise what the read port returns then, so the module
patches the newly written bytes into the output itself.

## Step 3: FPU, branch predictor and leftovers out

Goal: nothing left in the core whose timing depends on history, and nothing left
that the HFT design doesn't use.

| Removed | Notes |
|---|---|
| `rtl/fpu/` (8 files), FPU blocks in `RISCV_CPU.v`, `fpu_busy` | was only compiled with `ENABLE_FPU`, which was never defined |
| FLW / FSW / FP-op decoding in `Control.v` | with the FPU off, FSW still stored the *integer* register; now these opcodes are nops |
| `BHT.v`, `BTB.v`, `Predict_Taken`, `ID/EX_Predict_Taken`, `Wrong_Target`, `BTB_PC` | prediction was already switched off; now every taken branch/jump costs exactly 2 cycles |
| `csr_bloom_reject`, `csr_aes_op`, `csr_bloom_insert`, `csr_fuzzy_op` ports | accelerator counters |
| cache-miss, branch-miss, accelerator and FPU CSRs (`0xB00`-`0xB06`, `0x001`-`0x003`) | `CSR.v` rewritten, see its header |
| `uart_tx_stall`, `fpu_busy` inputs of `Hazard_Unit` | |
| FP, BHT/BTB and old CSR defines in `SYSTEM_DEF.vh` | |
| Zbb | `Zbb_Unit.v` was already left out in Step 1; nothing else used Zbb |

CSRs now: `mstatus` `0x300`, `mtvec` `0x305`, `mepc` `0x341`, `mcause` `0x342` (read/write),
`cycle` `0xC00` / `mcycle` `0xB00`, `instret` `0xC02` / `minstret` `0xB02` (read only).
CSR writes are skipped while the pipeline is frozen. No traps are taken.

New PC select (`Next_PC`): reset → 0, frozen → hold, taken branch or jump → `EX_Target`,
load-use stall → hold, otherwise PC + 4.

### Bugs found and fixed in Step 3

3. **A branch or jump to the very next instruction ran that instruction twice.**
   `Control.v` skipped the flush when the instruction already in ID was the target
   (left over from branch prediction), but `Next_PC` still sent the PC back to the
   target, so it was fetched again. Example: `beq x0, x0, +4` followed by `addi`.
   Fix: with no prediction, a taken branch or jump always flushes IF/ID and ID/EX.
   Found by: new `directed/branch_next` (and random programs now jump to the next
   instruction sometimes).

4. **CSRRWI / CSRRSI / CSRRCI used a register instead of the immediate.**
   The immediate forms use the 5-bit rs1 field as the value (zimm). The core read the
   register with that number. Fix: `CSR_W_Data = funct3[2] ? zimm : rs1 value`.
   Found by: new `directed/csr`.

5. **The ALU had a latch.** `Mul_Result` was only assigned in the MUL cases of a
   combinational `always`, so synthesis would have built a latch. Found by Verilator lint.
   Fix: default value at the top of the block.

## Step 4: hazard unit removed, timing is now an exact formula

The hazard unit only did one thing: hold IF/ID for a cycle when the instruction in ID
needed the result of a load in EX (load-use stall). Since Step 2 the data BRAM is read
one stage early, so the loaded value is ready at the start of MEM and the normal MEM->EX
forwarding path delivers it to the next instruction in time. The stall just wasted a
cycle. Removed:

| Removed | Notes |
|---|---|
| `Hazard_Unit.v` | whole module |
| `IF_ID_w`, `ID_EX_Flush_0` wires | IF/ID now only holds during a freeze (`IF_ID_w = !freeze`) |
| `ID_EX_Stall` input of `ID_EX` | bubbles now come only from taken branches/jumps |
| load-use case in `Next_PC` | `Next_PC` = reset ? 0 : freeze ? PC : taken ? target : PC + 4 |

**No new timing path.** The path load data → `MEM_Data` → forwarding mux → ALU was
always there in the hardware (the mux just never selected it right after a load), and
static timing analysis checks every path whatever the mux select is. So removing the
stall doesn't make the critical path any longer.

**Cycle counts after this step** (fewer is better):

| Program | Step 3 | Step 4 | Saved |
|---|---|---|---|
| directed/load_use | 123 | 98 | 20% |
| directed/byte_half | 63 | 50 | 21% |
| directed/loop | 686 | 636 | 7% |
| smoke (C) | 22,820 | 22,088 | 3% |
| 40 random programs | 17,388 | 17,066 | 2% |

**The core's timing is now a formula.** For any program:

    cycles = instructions + 2 x (taken branches + JAL + JALR) + 1 x (MMIO loads) + 3

measured from reset to the cycle the SYS_EXIT store is in MEM. `model/gen_core_vectors.py`
computes it from the ISS (which now counts taken branches/jumps and MMIO reads) and
`tb_core.v` checks it exactly for every program (check C8). It held for all 53 programs.
Step 5 adds a fixed cost per divide.

## Known gaps (fixed in later steps, the tests already know about them)

- DIV/DIVU/REM/REMU return 0 (divider not connected). Random/directed tests leave
  them out; `core_smoke` expects 0 from them (ISS switch `div_returns_zero`). Step 5.
- 50 MHz timing is not checked yet (Step 10). The longest paths are expected to be
  the multipliers and the load-data → forward → ALU → BRAM address path.
