#!/usr/bin/env bash
# Single-quoted bash -c snippets take their arguments positionally on purpose.
# shellcheck disable=SC2016
# Tests for lib/common.sh's setup_repo_pin*: the installer's files are fetched
# from the c4raven-server-setup commit tagged for the server's release, not
# from master.
#
#   bash tests/setup-pin-unit.sh
#
# No root, no network: the "setup repo" is a local bare repo (SETUP_REPO_GIT),
# the server checkout a local repo, and `sudo` a stub on PATH.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/setup-pin.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/shims"
printf '#!/bin/sh\n# test stub: never escalates\n"$@"\n' > "$T/shims/sudo"
chmod +x "$T/shims/sudo"
export PATH="$T/shims:$PATH" NO_COLOR=1 HOME=$T GIT_CONFIG_NOSYSTEM=1
[ "$(command -v sudo)" = "$T/shims/sudo" ] || { echo "sudo is not the stub; refusing to run"; exit 1; }
git config --global user.email test@example.invalid
git config --global user.name test
git config --global init.defaultBranch main

PASS=0; FAIL=0
ok_()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail_() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }

BASE=https://raw.githubusercontent.com/C4-Raven/c4raven-server-setup
ME=$(id -un)

# The setup repo: v2.5.24 lightweight, v2.5.25 annotated (its object is not
# the commit; the ^{} line is).
git init -q "$T/setup-work"
git -C "$T/setup-work" commit -q --allow-empty -m one
git -C "$T/setup-work" tag v2.5.24
C24=$(git -C "$T/setup-work" rev-parse HEAD)
git -C "$T/setup-work" commit -q --allow-empty -m two
git -C "$T/setup-work" tag -a -m release v2.5.25
C25=$(git -C "$T/setup-work" rev-parse HEAD)
git -C "$T/setup-work" commit -q --allow-empty -m three
git clone -q --bare "$T/setup-work" "$T/setup.git"
export SETUP_REPO_GIT="$T/setup.git"

# A server checkout one commit past v2.5.25, and one at an untagged v2.6.0.
git init -q "$T/server"
git -C "$T/server" commit -q --allow-empty -m a
git -C "$T/server" tag v2.5.25
git -C "$T/server" commit -q --allow-empty -m b
git init -q "$T/server26"
git -C "$T/server26" commit -q --allow-empty -m a
git -C "$T/server26" tag v2.6.0

# run [VAR=VAL ...] CODE: source lib/common.sh in a fresh shell with
# SETUP_REPO_RAW left to default (forced: a real /opt checkout must not count),
# run CODE, print SETUP_REPO_RAW last.
run() {
  local code=${*: -1}
  env SETUP_REPO_PIN_FLOOR=2.5.0 "${@:1:$#-1}" SETUP_REPO_RAW=preset bash -c '. "$1/lib/common.sh"; SETUP_REPO_RAW_AUTO=1; SETUP_REPO_RAW=$2/master; '"$code"'; echo "RAW=$SETUP_REPO_RAW"' _ "$REPO" "$BASE" 2>&1
}
raw() { sed -n 's/^RAW=//p' <<< "$1"; }

echo "== setup_repo_pin"
out=$(run 'setup_repo_pin v2.5.25')
check "an annotated tag: the commit it names (not the tag object)" test "$(raw "$out")" = "$BASE/$C25"
check "  ... and says which release" grep -q "c4raven-server-setup v2.5.25 (${C25:0:7})" <<< "$out"
out=$(run 'setup_repo_pin v2.5.24')
check "a lightweight tag: its commit" test "$(raw "$out")" = "$BASE/$C24"
out=$(run 'setup_repo_pin 2.5.25.post3.dev0+gabc')
check "a package version (2.5.25.post3...): v2.5.25" test "$(raw "$out")" = "$BASE/$C25"
out=$(run 'setup_repo_pin v2.6.0')
check "no such tag in the setup repo: master" test "$(raw "$out")" = "$BASE/master"
check "  ... with a warning" grep -q "has no v2.6.0 tag" <<< "$out"
out=$(run 'setup_repo_pin ""')
check "no release at all: master, with a warning" bash -c '[ "$(sed -n "s/^RAW=//p" <<< "$1")" = "$2/master" ] && grep -q "could not tell which Raven release" <<< "$1"' _ "$out" "$BASE"
out=$(run SETUP_REPO_GIT="$T/nowhere.git" 'setup_repo_pin v2.5.25')
check "setup repo unreachable: master, with a warning" bash -c '[ "$(sed -n "s/^RAW=//p" <<< "$1")" = "$2/master" ] && grep -q "did not answer" <<< "$1"' _ "$out" "$BASE"
out=$(run 'setup_repo_pin v2.5.24; setup_repo_pin v2.5.25')
check "pinned once: a second call changes nothing" test "$(raw "$out")" = "$BASE/$C24"

out=$(SETUP_REPO_RAW=file:///somewhere bash -c '. "$1/lib/common.sh"; setup_repo_pin v2.5.25; echo "RAW=$SETUP_REPO_RAW"' _ "$REPO" 2>&1)
check "SETUP_REPO_RAW set by the admin: left exactly as it is" test "$(raw "$out")" = "file:///somewhere"

echo "== from the install"
out=$(run "setup_repo_pin_checkout '$T/server' $ME")
check "a checkout past v2.5.25: the v2.5.25 commit" test "$(raw "$out")" = "$BASE/$C25"
out=$(run "setup_repo_pin_checkout '$T/server26' $ME")
check "a checkout at a release the setup repo has not tagged: master" test "$(raw "$out")" = "$BASE/master"
out=$(run "setup_repo_pin_checkout '$T/not-a-repo' $ME")
check "no checkout: master, with a warning" bash -c '[ "$(sed -n "s/^RAW=//p" <<< "$1")" = "$2/master" ] && grep -q "could not tell" <<< "$1"' _ "$out" "$BASE"
printf '#!/bin/sh\necho 2.5.24\n' > "$T/fakepy"; chmod +x "$T/fakepy"
out=$(run SETUP_REPO_PIN_OFFLINE=1 "setup_repo_pin_venv '$T/fakepy' $ME")
check "an offline venv at 2.5.24 (SETUP_REPO_PIN_OFFLINE=1): the v2.5.24 commit" test "$(raw "$out")" = "$BASE/$C24"
out=$(run SETUP_REPO_GIT="$T/nowhere.git" "setup_repo_pin_venv '$T/fakepy' $ME")
check "the offline layout: GitHub is not asked (no warning), master" \
  bash -c '[ "$(sed -n "s/^RAW=//p" <<< "$1")" = "$2/master" ] && ! grep -q "did not answer" <<< "$1"' _ "$out" "$BASE"

echo "== the floor (v2.5.25) and offline installs"
out=$(run SETUP_REPO_PIN_FLOOR=2.5.25 'setup_repo_pin v2.5.24')
check "a release older than the floor: master, not its old tag" test "$(raw "$out")" = "$BASE/master"
check "  ... with a warning" grep -q "older than v2.5.25" <<< "$out"
out=$(run SETUP_REPO_PIN_FLOOR=2.5.25 'setup_repo_pin v2.5.25')
check "the floor itself: its tag" test "$(raw "$out")" = "$BASE/$C25"
check "the default floor is 2.5.25" bash -c '. "$1/lib/common.sh" 2>/dev/null; [ "$SETUP_REPO_PIN_FLOOR" = 2.5.25 ]' _ "$REPO"
out=$(run RAVEN_OFFLINE_INSTALL=1 SETUP_REPO_GIT="$T/nowhere.git" 'setup_repo_pin v2.5.25')
check "RAVEN_OFFLINE_INSTALL=1: GitHub is not asked, master" \
  bash -c '[ "$(sed -n "s/^RAW=//p" <<< "$1")" = "$2/master" ] && ! grep -q "did not answer" <<< "$1"' _ "$out" "$BASE"
check "ls-remote gives up quickly (15 s, and on a stalled connection)" \
  bash -c 'grep -q "SETUP_REPO_PIN_TIMEOUT:-15" "$1" && grep -q "http.lowSpeedTime=10" "$1"' _ "$REPO/lib/common.sh"

echo "== install_poetry: a local SETUP_REPO_RAW without the file"
sed -n '/^install_poetry() {/,/^}/p' "$REPO/finish-install.sh" > "$T/ip.sh"
mkdir -p "$T/app"; git clone -q "$T/server" "$T/app/c4raven-server"
# curl: only GitHub's copy for the pinned commit (or master, if asked) exists.
ipr() {  # ipr SETUP_REPO_RAW [VAR=VAL...] -> the URLs tried, and what was installed
  local raw=$1; shift
  env TT="$T" SETUP_REPO_PIN_FLOOR=2.5.0 "$@" bash -c '
    . "$1/lib/common.sh" >/dev/null 2>&1
    SETUP_REPO_RAW=$2; SETUP_REPO_RAW_AUTO=0; APP_HOME=$3; APP_USER=$4
    curl() { local o u; while [ "$#" -gt 0 ]; do case "$1" in -o) o=$2; shift ;; -*) ;; *) u=$1 ;; esac; shift; done
      echo "tried $u"
      case "$u" in "${GOOD:-none}"/lib/poetry-requirements.txt) printf "poetry==2.2.1 --hash=sha256:%064d\n" 0 > "$o" ;; *) return 22 ;; esac; }
    retry() { "$@"; }
    as_app_sh() { case "$1" in *"cat > "*) cat > "$TT/req"; echo "stored $(head -c 13 "$TT/req")" ;; *) echo "pip ran" ;; esac; }
    q() { printf %q "$1"; }
    . "$5/ip.sh"
    rc=0; install_poetry python3 || rc=$?; echo "rc=$rc"' _ "$REPO" "$raw" "$T/app" "$ME" "$T" 2>&1
}
out=$(ipr file:///nowhere GOOD="$BASE/$C25")
check "file:// without the file: GitHub's copy for this release (v2.5.25)" \
  bash -c 'grep -q "^tried $2/$3/lib/poetry-requirements.txt" <<< "$1" && grep -q "^rc=0" <<< "$1" && grep -q "stored poetry==2.2.1" <<< "$1"' _ "$out" "$BASE" "$C25"
out=$(ipr file:///nowhere GOOD="$BASE/master" SETUP_REPO_GIT="$T/nowhere.git")
check "  ... no pinned copy: master's" bash -c 'grep -q "^tried $2/master/lib/poetry-requirements.txt" <<< "$1" && grep -q "^rc=0" <<< "$1"' _ "$out" "$BASE"
out=$(ipr https://example.invalid/raw GOOD=none)
check "another non-GitHub SETUP_REPO_RAW: no GitHub fallback" bash -c '! grep -q "raw.githubusercontent" <<< "$1" && grep -q "^rc=1" <<< "$1"' _ "$out"

echo "== the scripts use it"
check "update.sh pins before the nginx fixes (raven/legacy)" \
  bash -c 'grep -B1 "^    nginx_harden || true" "$1" | grep -q "setup_repo_pin_checkout"' _ "$REPO/update.sh"
check "update.sh pins before the nginx fixes (offline)" grep -q 'setup_repo_pin_venv "$PYTHON" "$APP_OWNER"; nginx_harden' "$REPO/update.sh"
check "finish-install.sh pins an existing checkout and a fresh clone" \
  bash -c '[ "$(grep -c "setup_repo_pin_checkout \"\$APP_HOME/c4raven-server\"" "$1")" -ge 2 ]' _ "$REPO/finish-install.sh"
check "finish-install.sh pins an offline install" grep -q 'setup_repo_pin_venv "$PY"' "$REPO/finish-install.sh"

echo "== other downloads are pinned"
check "finish-install.sh does not pipe install.python-poetry.org into python" bash -c '! grep -v "^ *#" "$1" | grep -q "install.python-poetry.org"' _ "$REPO/finish-install.sh"
check "finish-install.sh installs Poetry with pip --require-hashes" grep -q -- "--require-hashes --only-binary=:all: --no-deps" "$REPO/finish-install.sh"
check "finish-install.sh checks mediamtx's SHA-256 for every arch it maps" \
  bash -c 'for a in amd64 arm64 armv7; do grep -qE "^ +$a\) MTX_SHA256=[0-9a-f]{64} ;;" "$1" || exit 1; done; grep -q "sha256sum -c" "$1"' _ "$REPO/finish-install.sh"
check "finish-install.sh no longer asks the GitHub API (lastversion) for mediamtx" bash -c '! grep -q "lastversion" "$1"' _ "$REPO/finish-install.sh"
check "the MongoDB 4.4 image is pinned by digest" grep -qE '^FEDHUB_MONGO44_DIGEST=sha256:[0-9a-f]{64}$' "$REPO/lib/fedhub_engine.sh"

echo
echo "setup-pin-unit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
