#!/usr/bin/env bash
# Single-quoted bash -c snippets take their arguments positionally on purpose.
# shellcheck disable=SC2016
# Tests for lib/common.sh's updater_self_check: update.sh noticing that its
# own checkout is behind, offering to pull and start again, or warning.
#
#   bash tests/updater-self-check-unit.sh
#
# No root, no network: the "upstream" is a local bare repo, and `sudo` is a
# stub on PATH.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/self-check.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/shims"
printf '#!/bin/sh\n# test stub: never escalates\n"$@"\n' > "$T/shims/sudo"
chmod +x "$T/shims/sudo"
export PATH="$T/shims:$PATH" NO_COLOR=1 HOME=$T GIT_CONFIG_NOSYSTEM=1
[ "$(command -v sudo)" = "$T/shims/sudo" ] || { echo "sudo is not the stub; refusing to run"; exit 1; }
unset RAVEN_UPDATER_SELF_CHECK
git config --global user.email test@example.invalid
git config --global user.name test
git config --global init.defaultBranch main

PASS=0; FAIL=0
ok_()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail_() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }

# A checkout ($T/updater) of a bare upstream, plus a second clone to push from.
# The checkout's "script" just reports that it ran and with what.
setup() {
  rm -rf "$T/up.git" "$T/updater" "$T/other"
  git init -q --bare "$T/up.git"
  git clone -q "$T/up.git" "$T/updater" 2>/dev/null
  printf '#!/bin/bash\necho "rerun args=$* check=${RAVEN_UPDATER_SELF_CHECK:-}"\n' > "$T/updater/script.sh"
  git -C "$T/updater" add script.sh && git -C "$T/updater" commit -qm one && git -C "$T/updater" push -q origin main 2>/dev/null
  git clone -q "$T/up.git" "$T/other" 2>/dev/null
}
upstream_commit() {
  echo "$1" >> "$T/other/notes"; git -C "$T/other" add notes
  git -C "$T/other" commit -qm "$1" && git -C "$T/other" push -q origin main 2>/dev/null
}
# run [VAR=VAL ...] -- one self check in a fresh shell; prints its output.
run() {
  env "$@" bash -c '. "$1/lib/common.sh"; updater_self_check "$2" "$2/script.sh" a b; echo "carried on"' _ "$REPO" "$T/updater" 2>&1
}

echo "== current"
setup
out=$(run UPDATER_TTY="$T/no-tty")
check "up to date: says so and carries on" bash -c 'grep -q "this updater is current" <<< "$1" && grep -q "carried on" <<< "$1"' _ "$out"

echo "== behind, unattended"
upstream_commit two; upstream_commit three
out=$(run UPDATER_TTY="$T/no-tty")
check "behind with no terminal: warns with the count and the command" bash -c 'grep -q "2 commit(s) behind" <<< "$1" && grep -q "git pull --ff-only" <<< "$1"' _ "$out"
check "  ... and carries on with the old scripts" grep -q "carried on" <<< "$out"
check "  ... without pulling" test ! -e "$T/updater/notes"

echo "== behind, interactive"
echo n > "$T/answer"
out=$(run UPDATER_TTY="$T/answer")
check "answer n: warns and carries on" bash -c 'grep -q "behind" <<< "$1" && grep -q "carried on" <<< "$1"' _ "$out"
check "  ... without pulling" test ! -e "$T/updater/notes"
echo > "$T/answer"   # Enter = yes (a blank line)
out=$(run UPDATER_TTY="$T/answer")
check "answer Enter: pulls" test -e "$T/updater/notes"
check "  ... and starts the script again with its arguments, check turned off" grep -q "rerun args=a b check=0" <<< "$out"
check "  ... instead of carrying on" bash -c '! grep -q "carried on" <<< "$1"' _ "$out"

echo "== local changes"
setup; upstream_commit two
echo "# local edit" >> "$T/updater/script.sh"
echo > "$T/answer"
out=$(run UPDATER_TTY="$T/answer")
check "a modified checkout is never pulled: warns instead" bash -c 'grep -q "behind" <<< "$1" && grep -q "carried on" <<< "$1"' _ "$out"
check "  ... and keeps the edit" grep -q "local edit" "$T/updater/script.sh"

echo "== can't tell"
setup
git -C "$T/updater" remote set-url origin "$T/missing.git"
upstream_commit two
out=$(run UPDATER_TTY="$T/no-tty")
check "upstream unreachable: says it couldn't check and carries on" bash -c 'grep -q "could not check" <<< "$1" && grep -q "carried on" <<< "$1" && ! grep -q "warn" <<< "$1"' _ "$out"
out=$(run RAVEN_UPDATER_SELF_CHECK=0)
check "RAVEN_UPDATER_SELF_CHECK=0: skipped silently" test "$out" = "carried on"

echo "== a copy that is not a git checkout (the Rocky 9 downloads install one)"
# copy DATE: the installed copy, and a GitHub-style archive packed from DATE+50.
copy() {
  rm -rf "$T/updater" "$T/updater.previous" "$T/repo-master" "${T:?}/home"
  mkdir -p "$T/updater" "$T/repo-master" "$T/home/c4raven-server/.git"
  printf '#!/bin/bash\necho "rerun args=$* check=${RAVEN_UPDATER_SELF_CHECK:-} $(cat "$(dirname "$0")/which")"\n' \
    | tee "$T/updater/script.sh" "$T/repo-master/script.sh" >/dev/null
  touch "$T/repo-master/update.sh"
  echo old > "$T/updater/which"; echo new > "$T/repo-master/which"
  echo "$1 abc" > "$T/updater/SNAPSHOT"; echo "150 def" > "$T/repo-master/SNAPSHOT"
  tar -czf "$T/master.tar.gz" -C "$T" repo-master
}
srun() { run RAVEN_HOME="$T/home" UPDATER_TARBALL="file://$T/master.tar.gz" "$@"; }
copy 100
out=$(srun UPDATER_TTY="$T/no-tty")
check "older, no terminal: warns, carries on, changes nothing" bash -c 'grep -q "there is a newer updater" <<< "$1" && grep -q "carried on" <<< "$1" && [ "$(cat "$2/which")" = old ]' _ "$out" "$T/updater"
echo > "$T/answer"
out=$(srun UPDATER_TTY="$T/answer")
check "older, Enter: replaced and started again with its arguments" grep -q "rerun args=a b check=0 new" <<< "$out"
check "  ... the old copy is kept" test "$(cat "$T/updater.previous/which")" = old
copy 100
out=$(srun UPDATER_TTY="$T/no-tty" RAVEN_UPDATER_SELF_UPDATE=1)
check "RAVEN_UPDATER_SELF_UPDATE=1: replaced without asking" grep -q "check=0 new" <<< "$out"
copy 150
out=$(srun UPDATER_TTY="$T/answer")
check "same commit: current" bash -c 'grep -q "this updater is current" <<< "$1" && grep -q "carried on" <<< "$1"' _ "$out"
copy 200
out=$(srun UPDATER_TTY="$T/answer")
check "newer than master: never replaced by an older one" test "$(cat "$T/updater/which")" = old
copy '$Format:%ct'
out=$(srun UPDATER_TTY="$T/answer")
check "copied by hand, date not filled in: offered the newer one" grep -q "check=0 new" <<< "$out"
copy 100
out=$(srun UPDATER_TTY="$T/answer" UPDATER_TARBALL="file://$T/missing.tar.gz")
check "GitHub unreachable: says so and carries on" bash -c 'grep -q "could not check" <<< "$1" && grep -q "carried on" <<< "$1"' _ "$out"
rm -rf "$T/home/c4raven-server"; ln -s x "$T/home/venv"
out=$(srun UPDATER_TTY="$T/answer")
check "offline install: no download, says a newer bundle brings a newer one" bash -c 'grep -q "offline download" <<< "$1" && grep -q "carried on" <<< "$1"' _ "$out"
check "SNAPSHOT is stamped when git packs it" bash -c 'cd "$1" && grep -q "export-subst" .gitattributes && grep -q "Format:%ct" SNAPSHOT' _ "$REPO"

echo "== wiring"
l_check=$(grep -n 'updater_self_check "\$HERE" "\$HERE/update.sh" "\$@"' "$REPO/update.sh" | head -n 1 | cut -d: -f1)
l_lock=$(grep -n 'flock -n 9' "$REPO/update.sh" | head -n 1 | cut -d: -f1)
check "update.sh checks itself before taking the lock or touching anything" test -n "$l_check" -a -n "$l_lock" -a "${l_check:-99999}" -lt "${l_lock:-0}"

echo
echo "updater-self-check-unit: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
