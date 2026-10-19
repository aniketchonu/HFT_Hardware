"""
test_multi_iss.py - checks model/multi_iss.py: three cores in lockstep, sharing one
RAM through the 3-way arbiter (Step 14).

Small hand-worked programs. The full check against the hardware is
tb/top/tb_tri_core.v (three real cores, exact exit cycles); these cases make sure
the model's own rules are what the docs say: one access per cycle, the core
waiting longest first, then H > L > M, one cycle per wait, a store with a divide
behind it asks only after the divide.
"""
from minitest import check, check_eq, run_tests
import hw_defs as H
from multi_iss import TriCore
from rv32_asm import i_op, jal, li, load, r_op, store
from rv32im_iss import ISS, PIPE_FILL

SH, MM = 28, 30
EXIT = H.ADDR_SYS + H.SYS_EXIT_OFF - (H.MMIO_PREFIX << 28)


def prog(body, exit_reg=0):
    return li(SH, H.ADDR_SHARED) + li(MM, H.MMIO_PREFIX << 28) + body + [store("sw", exit_reg, MM, EXIT), jal(0, 0)]


def alone_cycles(p):
    iss = ISS(p)
    r = iss.run()
    return iss.model_cycles() + PIPE_FILL, r


def test_no_shared_access_same_as_one_core():
    p = prog([i_op("addi", 5, 0, 7), r_op("mul", 6, 5, 5), r_op("div", 7, 6, 5)], 7)
    sim = TriCore([(p, [])] * 3).run()
    want, r = alone_cycles(p)
    for i in range(3):
        check_eq(sim.cycles(i), want, f"core {i} cycles")
        check_eq(sim.cores[i].result.exit_code, 7)
    check_eq(sim.waits, [0, 0, 0])


def test_two_at_once_h_first_then_l():
    p = prog([i_op("addi", 5, 0, 1), store("sw", 5, SH, 0)])
    q = prog([i_op("addi", 5, 0, 2), store("sw", 5, SH, 0)])
    sim = TriCore([(p, []), (prog([]), []), (q, [])]).run()
    check_eq([(c, s) for _, c, s in sim.grants], [(2, True), (0, True)], "H first, L one cycle later")
    check_eq(sim.grants[1][0], sim.grants[0][0] + 1)
    check_eq(sim.waits, [1, 0, 0])
    check_eq(sim.shared[0], 1, "L's store is the last one")
    want, _ = alone_cycles(p)
    check_eq(sim.cycles(0), want + 1, "L finishes one cycle later")
    check_eq(sim.cycles(2), want)


def test_all_three_every_cycle_take_turns():
    body = [store("sw", 5, SH, 4)] * 4
    progs = [(prog([i_op("addi", 5, 0, c + 1)] + body), []) for c in range(3)]
    sim = TriCore(progs).run()
    order = [c for _, c, _ in sim.grants]
    check_eq(order[:6], [2, 0, 1, 2, 0, 1], "H, L, M, H, L, M: the core waiting longest goes first")
    edges = [e for e, _, _ in sim.grants]
    check_eq(edges, list(range(edges[0], edges[0] + 12)), "one access on every cycle, none lost")
    check(max(sim.waits) <= 8, "nobody starves")


def test_load_sees_earlier_store():
    w = prog([i_op("addi", 5, 0, 42), store("sw", 5, SH, 8)])
    r = prog([i_op("addi", 0, 0, 0)] * 6 + [load("lw", 10, SH, 8)], 10)
    sim = TriCore([(w, []), (r, []), (prog([]), [])]).run()
    check_eq(sim.cores[1].result.exit_code, 42)


def test_store_with_a_divide_behind_asks_after_the_divide():
    p = prog([i_op("addi", 5, 0, 9), i_op("addi", 6, 0, 3), store("sw", 5, SH, 0), r_op("div", 7, 5, 6)])
    q = prog([i_op("addi", 5, 0, 1)] + [i_op("addi", 0, 0, 0)] * 34 + [store("sw", 5, SH, 0)])
    sim = TriCore([(p, []), (prog([]), []), (q, [])]).run()
    e_l = [e for e, c, _ in sim.grants if c == 0][0]
    e_h = [e for e, c, _ in sim.grants if c == 2][0]
    iss = ISS(p)
    for _ in range(len(li(SH, H.ADDR_SHARED) + li(MM, H.MMIO_PREFIX << 28)) + 2):
        iss.step(); iss.result.steps += 1
    check_eq(e_l - sim.waits[0], iss.model_cycles() + 4 + 33, "L's store asks 33 cycles late (the divide)")
    check_eq(sim.waits[0], 1, "and collides with H's store there: L waits one cycle")
    check(e_h < e_l, "H first")


def test_exit_codes_and_regs_kept():
    p = prog([i_op("addi", 10, 0, 5), store("sw", 10, SH, 0), load("lw", 11, SH, 0)], 11)
    sim = TriCore([(p, [])] * 3).run()
    for i in range(3):
        check_eq(sim.cores[i].result.exit_code, 5)
        check_eq(sim.cores[i].result.regs[11], 5)
    want, _ = alone_cycles(p)
    check(sum(sim.waits) > 0, "they collide")
    for i in range(3):
        check_eq(sim.cycles(i), want + sim.waits[i], f"core {i}: cycles = alone + cycles waited")


if __name__ == "__main__":
    run_tests(globals())
