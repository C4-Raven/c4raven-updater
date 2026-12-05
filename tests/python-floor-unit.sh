#!/usr/bin/env bash
# Single-quoted bash -c snippets take their arguments positionally on purpose.
# shellcheck disable=SC2016
# Tests for the Python floor (c4raven-server >= 2.5.25 needs 3.11.5 .. <3.15):
# lib/common.sh's python_floor_ok, and update.sh stopping before it changes
# anything when the server's Python is older.
#
#   bash tests/python-floor-unit.sh
#
# No root, no network: the Pythons are stand-ins that report a version.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/python-floor.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/shims" "$T/py"
printf '#!/bin/sh\n# test stub: never escalates\n"$@"\n' > "$T/shims/sudo"
chmod +x "$T/shims/sudo"
export PATH="$T/shims:$T/py:$PATH" NO_COLOR=1 HOME=$T
[ "$(command -v sudo)" = "$T/shims/sudo" ] || { echo "sudo is not the stub; refusing to run"; exit 1; }

PASS=0; FAIL=0
ok_()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail_() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }

# fakepy NAME X.Y.Z -- answers python_floor_ok's two questions with the real
# comparison, done on X.Y.Z instead of its own version.
fakepy() {
  cat > "$T/py/$1" <<EOF
#!/bin/bash
case "\$2" in
  *print*) echo "$2" ;;
  *) v="$2"; IFS=. read -r a b c <<< "\$v"
     [ "\$a" -eq 3 ] && { [ "\$b" -gt 11 ] || { [ "\$b" -eq 11 ] && [ "\$c" -ge 5 ]; }; } && [ "\$b" -lt 15 ] ;;
esac
EOF
  chmod +x "$T/py/$1"
}
fakepy py310 3.10.12; fakepy py3112 3.11.2; fakepy py3115 3.11.5; fakepy py3123 3.12.3; fakepy py315 3.15.0
ME=$(id -un)
floor() {  # floor PYTHON -> "rc version"
  SETUP_REPO_RAW=x bash -c '. "$1/lib/common.sh"; rc=0; python_floor_ok "$2" "$3" || rc=$?; echo "$rc $PY_FLOOR_VERSION"' _ "$REPO" "$ME" "$1" 2>&1
}

echo "== python_floor_ok"
check "Ubuntu 22.04's 3.10.12: too old" test "$(floor py310)" = "1 3.10.12"
check "Debian 12's 3.11.2: too old" test "$(floor py3112)" = "1 3.11.2"
check "3.11.5: enough" test "$(floor py3115)" = "0 3.11.5"
check "Ubuntu 24.04's 3.12.3: enough" test "$(floor py3123)" = "0 3.12.3"
check "3.15: above the range" test "$(floor py315)" = "1 3.15.0"
check "by path too" test "$(floor "$T/py/py3123")" = "0 3.12.3"
check "no such Python: 2" test "$(floor no-such-python)" = "2 "
if command -v python3 >/dev/null; then
  want=$(python3 -c 'import sys; print(0 if (3,11,5) <= sys.version_info[:3] < (3,15) else 1)')
  check "this machine's real python3 is judged by its real version" bash -c '[ "$(cut -d" " -f1 <<< "$1")" = "$2" ]' _ "$(floor python3)" "$want"
fi

echo "== update.sh"
U="$REPO/update.sh"
l_check=$(grep -n 'python_floor_ok "$APP_OWNER" "$PYCHECK"' "$U" | head -1 | cut -d: -f1)
l_backup=$(grep -n '^mkdir -m 700 "$BACKUP_DIR"' "$U" | head -1 | cut -d: -f1)
l_git=$(grep -n '^    git_update "$SERVER_SRC_DIR"' "$U" | head -1 | cut -d: -f1)
check "checks the Python before the backup and before the checkout moves" \
  bash -c '[ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ "$1" -lt "$2" ] && [ "$1" -lt "$3" ]' _ "$l_check" "$l_backup" "$l_git"
check "  ... and stops (die) when it is too old, saying nothing changed" \
  bash -c 'sed -n "/python_floor_ok \"\$APP_OWNER\"/,/esac/p" "$1" | grep -q "die \"This server.s Python is .*Nothing has been changed"' _ "$U"
check "  ... asks the venv first" grep -q '^    PYCHECK="$PYTHON"$' "$U"

echo
echo "python-floor-unit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
