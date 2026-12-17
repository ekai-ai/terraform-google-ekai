# shellcheck shell=bash
# One line per check: ✓ fine, ⚠ works but worth fixing, ✗ won't work.
# CHECK_FAILURES counts the ✗ lines.

CHECK_FAILURES=0

check_ok() { echo "  ✓ $*"; }
check_warn() { echo "  ⚠ $*"; }
check_fail() {
  echo "  ✗ $*"
  CHECK_FAILURES=$((CHECK_FAILURES + 1))
}
