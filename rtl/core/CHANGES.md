# rtl/core: notes and changes

The processor is a 5-stage RV32IM pipeline. Top module: `RISCV_CPU` in `RISCV_CPU.v`.

## Removed in Step 1

| File | Why |
|---|---|
| `Zbb_Unit.v` | Not used by `RISCV_CPU`, and it doesn't even compile (uses `ALU_CTRL_CLZ` etc. that `SYSTEM_DEF.vh` never defines) |
| `RAS_Unit.v` | Not used by `RISCV_CPU` |
| caches, AES, bloom filter, fuzzy search, 7-seg, old top level, old MMIO | Not part of the HFT design. Our own memory (Step 2) and MMIO decoder (Step 6) replace them |

`Div_Unit.v` is not connected yet either, but we keep it because Step 5 wires it in.
`rtl/fpu/` is only here because `RISCV_CPU` still instantiates the FPU; Step 3 removes both.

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

## Known gaps (fixed in later steps, the tests already know about them)

- DIV/DIVU/REM/REMU return 0 (divider not connected). Random/directed tests leave
  them out; `core_smoke` expects 0 from them (ISS switch `div_returns_zero`). Step 5.
- The testbench memory answers in the same cycle (like a cache hit). With that, the
  hazard unit's load-use stall is never actually needed, so a broken load-use stall
  would still pass. Step 2 puts real (1-cycle) BRAM behind the core and this becomes
  testable.
