#!/usr/bin/env bash
# Tests for lib/common.sh's upstream_rewritten / follow_rewritten_upstream: a checkout whose
# upstream history was rewritten (force-pushed, new commit ids, changed file contents) follows it
# when it only ever had upstream's commits, and refuses when it has its own work.
#
#   bash tests/updater-rewrite-unit.sh
#
# No root, no network: the "upstream" is a local bare repo.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/rewrite.XXXXXX")
trap 'rm -rf "$T"' EXIT
export NO_COLOR=1 HOME=$T GIT_CONFIG_NOSYSTEM=1
git config --global user.email test@example.invalid
git config --global user.name test
git config --global init.defaultBranch main

# shellcheck source=../lib/common.sh
. "$REPO/lib/common.sh"

# Commits at fixed, distinct times, as real history has (a rewrite keeps them)
at() { GIT_AUTHOR_DATE="@$1 +0000" GIT_COMMITTER_DATE="@$1 +0000" "${@:2}"; }

PASS=0; FAIL=0
ok_()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail_() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }
not() { ! "$@"; }

# Upstream with two commits; a clone of it ($T/co); then upstream rewritten: new root, new
# contents (as a history scrub would leave it), force-pushed; the clone fetches.
setup() {
  rm -rf "$T/up.git" "$T/co" "$T/w"
  git init -q --bare "$T/up.git"
  git clone -q "$T/up.git" "$T/w" 2>/dev/null
  echo "old name" > "$T/w/f"; git -C "$T/w" add f; at 1700000000 git -C "$T/w" commit -qm one
  echo "more" >> "$T/w/f"; at 1700000100 git -C "$T/w" commit -qam two
  git -C "$T/w" push -q origin main 2>/dev/null
  git clone -q "$T/up.git" "$T/co" 2>/dev/null
  rm -rf "$T/w"; git init -q "$T/w"
  echo "new name" > "$T/w/f"; git -C "$T/w" add f; at 1700000000 git -C "$T/w" commit -qm one
  echo "more" >> "$T/w/f"; at 1700000100 git -C "$T/w" commit -qam two
  echo "next" >> "$T/w/f"; at 1700000200 git -C "$T/w" commit -qam three
  git -C "$T/w" push -q --force "$T/up.git" main 2>/dev/null
  git -C "$T/co" fetch -q --force origin main 2>/dev/null
}

echo "== a clean checkout of the old history follows the rewrite"
setup
old=$(git -C "$T/co" rev-parse HEAD)
check "fast-forward is impossible (unrelated histories)" bash -c '! git -C "$1" merge --ff-only -q origin/main 2>/dev/null' _ "$T/co"
check "recognised as a rewrite" upstream_rewritten "$T/co" refs/remotes/origin/main
short=$(follow_rewritten_upstream "$T/co" refs/remotes/origin/main)
check "moved onto the new history" test "$(git -C "$T/co" rev-parse HEAD)" = "$(git -C "$T/co" rev-parse origin/main)"
check "old commits kept on pre-rewrite-$short" test "$(git -C "$T/co" rev-parse "pre-rewrite-$short")" = "$old"
check "files are the new ones" grep -qx "next" "$T/co/f"
check "a second check is not a rewrite any more" not upstream_rewritten "$T/co" refs/remotes/origin/main

echo "== a checkout with its own commit is left alone"
setup
echo "local work" >> "$T/co/f"; at 1700000150 git -C "$T/co" commit -qam "local"
check "not treated as a rewrite" not upstream_rewritten "$T/co" refs/remotes/origin/main

echo "== a checkout with modified files is left alone"
setup
echo "edit" >> "$T/co/f"
check "not treated as a rewrite" not upstream_rewritten "$T/co" refs/remotes/origin/main

echo "== an ordinary fast-forward is not a rewrite"
rm -rf "$T/up.git" "$T/co" "$T/w"
git init -q --bare "$T/up.git"; git clone -q "$T/up.git" "$T/w" 2>/dev/null
echo a > "$T/w/f"; git -C "$T/w" add f; git -C "$T/w" commit -qm a; git -C "$T/w" push -q origin main 2>/dev/null
git clone -q "$T/up.git" "$T/co" 2>/dev/null
echo b >> "$T/w/f"; git -C "$T/w" commit -qam b; git -C "$T/w" push -q origin main 2>/dev/null
git -C "$T/co" fetch -q origin main 2>/dev/null
check "not treated as a rewrite" not upstream_rewritten "$T/co" refs/remotes/origin/main

echo "== a squash to one new commit (new dates) is followed through the reflog"
# The clone sits on an older commit with HEAD detached (as the packaged
# installs leave it), and the clone and the forced fetch land in the same
# second: `git reflog show` would skip the clone entry there.
squash_setup() {
  rm -rf "$T/up.git" "$T/co" "$T/w"
  git init -q --bare "$T/up.git"
  git clone -q "$T/up.git" "$T/w" 2>/dev/null
  echo "old name" > "$T/w/f"; git -C "$T/w" add f; at 1700000000 git -C "$T/w" commit -qm one
  echo "more" >> "$T/w/f"; at 1700000100 git -C "$T/w" commit -qam two
  git -C "$T/w" push -q origin main 2>/dev/null
  git clone -q "$T/up.git" "$T/co" 2>/dev/null
  git -C "$T/co" checkout -q --detach HEAD~1
  rm -rf "$T/w"; git init -q "$T/w"
  echo "new name" > "$T/w/f"; git -C "$T/w" add f; at 1800000000 git -C "$T/w" commit -qm squashed
  git -C "$T/w" push -q --force "$T/up.git" main 2>/dev/null
  git -C "$T/co" fetch -q --force origin main 2>/dev/null
}
squash_setup
check "detached older commit recognised as a rewrite" upstream_rewritten "$T/co" refs/remotes/origin/main

echo "== through a runner (as update.sh passes as_app)"
setup
runner() { "$@"; }
check "recognised with a runner" upstream_rewritten "$T/co" refs/remotes/origin/main runner

printf '\nupdater-rewrite: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
