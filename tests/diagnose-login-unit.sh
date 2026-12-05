#!/usr/bin/env bash
# Single-quoted bash -c snippets take their arguments positionally on purpose.
# shellcheck disable=SC2016
# Tests for diagnose-login.sh's "no administrator" hint: the create-admin
# command it prints for each layout, and that it is printed only when no
# account has the administrator role. Only the hint's own code is run (taken
# out of the script): the script itself logs in to the local server.
#
#   bash tests/diagnose-login-unit.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/diagnose-login.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/shims"
# sudo: runs the command as this user; `-u postgres psql` answers $T/nadmin.
cat > "$T/shims/sudo" <<'EOF'
#!/bin/bash
if [ "$1" = -u ]; then
  shift 2; [ "$1" = -H ] && shift
  [ "$1" = psql ] && { cat "$T/nadmin"; exit 0; }
fi
"$@"
EOF
chmod +x "$T/shims/sudo"
export PATH="$T/shims:$PATH" T

PASS=0; FAIL=0
ok_()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail_() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }

# The hint, from "# Nobody with the administrator role" to the blank line after it.
sed -n '/^# Nobody with the administrator role/,/^$/p' "$REPO/diagnose-login.sh" > "$T/hint.sh"
check "the hint's code is there" grep -q 'flask raven create-admin' "$T/hint.sh"
hint() {  # hint HOME NADMIN [tak]
  mkdir -p "$1/data"
  echo "$2" > "$T/nadmin"
  if [ "${3:-}" = tak ]; then echo "RAVEN_TAK_SERVER_MODE: true" > "$1/data/config.yml"; else : > "$1/data/config.yml"; fi
  RAVEN_HOME=$1 DATA=$1/data DBNAME=raven bash -c '. "$1"' _ "$T/hint.sh" 2>&1
}

echo "== source install (/crw/raven)"
mkdir -p "$T/crw/raven/c4raven-server/.git"
out=$(hint "$T/crw/raven" 0)
check "no administrator: says so" grep -q "No account has the administrator role" <<< "$out"
check "  ... runs create-admin with poetry in the checkout, as raven" \
  grep -qF "sudo -u raven -H bash -lc 'cd $T/crw/raven/c4raven-server && FLASK_APP=raven.app RAVEN_DATA_FOLDER=$T/crw/raven/data poetry run flask raven create-admin'" <<< "$out"
out=$(hint "$T/crw/raven" 1)
check "an administrator exists: no hint" test -z "$out"
out=$(hint "$T/crw/raven" "")
check "the database could not be asked: no hint" test -z "$out"
out=$(hint "$T/crw/raven" 0 tak)
check "TAK Server mode: points at TAK Server's tools, not create-admin" \
  bash -c 'grep -q "TAK Server mode" <<< "$1" && ! grep -q "create-admin" <<< "$1"' _ "$out"

echo "== offline package (/opt/raven, venv)"
mkdir -p "$T/opt/raven/venv/bin"
out=$(hint "$T/opt/raven" 0)
check "runs the venv's flask, with the data folder" \
  grep -qF "sudo -u raven -H bash -lc 'cd $T/opt/raven/data && FLASK_APP=raven.app RAVEN_DATA_FOLDER=$T/opt/raven/data $T/opt/raven/venv/bin/flask raven create-admin'" <<< "$out"

echo "== the login test's password"
sed -n '/^login_test() {/,/^}/p' "$REPO/diagnose-login.sh" > "$T/login.sh"
mkdir -p "$T/pyshim"
# python3 stand-in: notes its argv and whether the password reached it.
cat > "$T/pyshim/python3" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$T/py-argv"
printf '%s' "${DIAG_LOGIN_PASS:-}" > "$T/py-env"
cat > /dev/null
EOF
chmod +x "$T/pyshim/python3"
PATH="$T/pyshim:$PATH" LOGIN_USER=Admin LOGIN_PASS='s3cret-Pa55' bash -c '. "$1"; login_test https://127.0.0.1:1 ""' _ "$T/login.sh" >/dev/null 2>&1
check "the password is not on python3's command line (ps shows it)" bash -c '[ -s "$1" ] && ! grep -q "s3cret-Pa55" "$1"' _ "$T/py-argv"
check "  ... it reaches python3 through the environment" test "$(cat "$T/py-env")" = s3cret-Pa55

echo
echo "diagnose-login-unit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
