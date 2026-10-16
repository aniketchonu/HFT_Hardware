"""
minitest.py - a tiny test runner so the Python tests need nothing but Python.

In a test file:
    from minitest import run_tests, check
    def test_something():
        check(1 + 1 == 2, "maths broke")
    if __name__ == "__main__":
        run_tests(globals())

Every function whose name starts with test_ is run. The file prints one line per
test and ends with "TEST PASSED" or "TEST FAILED" (scripts/run_tests.py looks for
exactly those words), and exits with 0 or 1.
"""
import sys
import traceback
from pathlib import Path

# let tests import the model modules (model/) no matter where they are run from
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))


class SkipTest(Exception):
    pass


def check(cond, msg="check failed"):
    if not cond:
        raise AssertionError(msg)


def check_eq(got, want, what=""):
    if got != want:
        raise AssertionError(f"{what}: got {got!r}, want {want!r}")


def skip(reason):
    raise SkipTest(reason)


def run_tests(namespace):
    tests = [(n, f) for n, f in namespace.items() if n.startswith("test_") and callable(f)]
    failed = skipped = 0
    for name, fn in tests:
        try:
            fn()
            print(f"  ok    {name}")
        except SkipTest as e:
            skipped += 1
            print(f"  skip  {name}: {e}")
        except Exception:  # noqa: BLE001 - we want every failure reported
            failed += 1
            print(f"  FAIL  {name}")
            traceback.print_exc(limit=3)
    print(f"{len(tests) - failed - skipped} passed, {failed} failed, {skipped} skipped")
    print("TEST FAILED" if failed else "TEST PASSED")
    sys.exit(1 if failed else 0)
