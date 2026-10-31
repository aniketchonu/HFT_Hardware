# rtl/core3: core H's 3-stage core (Step 28)

Built when `hft_soc.v` has `CORE_H_KIND = 1`; otherwise core H is the 5-stage
`rtl/core/RISCV_CPU.v` as before. The rules it follows (timing, CSRs, the interrupt)
are in `docs/PHASE3_SPEC.md` section 9. Each file's header says what it does.

## Where it came from

Our Lab 5B 3-stage pipeline. Its files were first copied in unchanged, then changed:

| Lab file | Here | What changed |
|---|---|---|
| `opcode.vh` | `c3_opcode.vh` | include guard; localparams for the funct3 values, M extension, CSRs, `mret` |
| `IF_ID.v` | `c3_fd.v` | fetch + decode in one stage; ID -> EX register with hold (freeze) and bubble (redirect / interrupt); M, CSR, `mret`, AUIPC decoded |
| `execute.v` | `c3_ex.v` | registers read here with forwarding from WB (no stalls); a taken branch costs exactly 1 bubble; own address adder for loads / stores; store data lined up here |
| `wb.v` | `c3_wb.v` | D-BRAM and the MMIO bus (the same handshake as the 5-stage core: one stall per MMIO read) |
| `pipeline.v` | `RISCV_CPU3.v` | the same ports as `RISCV_CPU.v` + `irq`; one freeze for MMIO, divide and arbiter |
| - | `core3_rf.v` | the 32 registers, with forwarding from WB |
| - | `core3_md.v` | mul (the 5-stage core's `ALU.v`) and div (`div_unit` / `div_r4`) |
| - | `core3_csr.v` | CSRs, the interrupt, `mret` |

## Bugs found on the way

- `srai` / `sra` shifted in zeros: in `sub ? $signed(a) >>> n : a >> n` the unsigned
  other branch makes the whole expression unsigned. Fixed with a separate signed wire
  (`sra_result` in `c3_ex.v`). Found by `core3` (directed `forwarding`).

## Tests

`core3`, `core3_freeze`, `core3_irq`, `soc_h3` (`python scripts/run_tests.py core3 soc_h3`);
mutation checks in `docs/VERIFICATION.md`.
