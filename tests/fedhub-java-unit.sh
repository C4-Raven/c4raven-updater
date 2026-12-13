#!/usr/bin/env bash
# shellcheck disable=SC2016
# Tests for lib/fedhub.sh's Java choice: the Java a Federation Hub's jars
# were built for (5.8: 17, 5.9: 25) is installed if missing and made the
# default java.
#
#   bash tests/fedhub-java-unit.sh
#
# No root, no network: as_root, pkg_install, java and alternatives are stubs.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/fedhub-java.XXXXXX")
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok_()  { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has()  { case "$1" in *"$2"*) ok_ ;; *) bad "$3 (wanted '$2' in: $1)" ;; esac; }

# jar MAJOR DIR -- a manager jar whose classes are Java MAJOR.
jar() {
  mkdir -p "$2/jars"
  python3 -I - "$2/jars/federation-hub-manager.jar" "$1" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1], "w")
z.writestr("BOOT-INF/classes/tak/server/federation/hub/ui/manage/AuthManager.class",
           b"\xca\xfe\xba\xbe\x00\x00" + (int(sys.argv[2]) + 44).to_bytes(2, "big") + b"x")
z.close()
PY
}

# run FAMILY DEFAULT INSTALLED... -- fh_hub_java with a default java of
# DEFAULT and fake JVMs for INSTALLED; prints its output and the calls made.
run() {
  local fam=$1 def=$2; shift 2
  bash -c '
    T=$1 fam=$2 def=$3; shift 3
    source "'"$REPO"'/lib/fedhub.sh" >/dev/null 2>&1
    ok()    { echo "ok: $*"; }
    fixed() { echo "fixed: $*"; }
    die()   { echo "die: $*"; exit 1; }
    as_root() { echo "as_root $*" >> "$T/calls"; [ "$1" = alternatives ] || [ "$1" = update-alternatives ] && { basename "$(dirname "$(dirname "$4")")" | sed "s/[^0-9]*\([0-9]*\).*/\1/" > "$T/default"; return 0; }; "$@"; }
    pkg_install() { echo "pkg_install $*" >> "$T/calls"; n=$(echo "$1" | sed "s/[^0-9]*\([0-9]*\).*/\1/"); mkjvm "$n"; }
    mkjvm() { mkdir -p "$T/jvm/java-$1-openjdk/bin"; printf "#!/bin/sh\necho \"openjdk version \\\"$1.0.1\\\"\" >&2\n" > "$T/jvm/java-$1-openjdk/bin/java"; chmod +x "$T/jvm/java-$1-openjdk/bin/java"; }
    fh_java_major() { cat "$T/default"; }
    fh_java_bin() { [ -x "$T/jvm/java-$1-openjdk/bin/java" ] && printf %s "$T/jvm/java-$1-openjdk/bin/java"; return 0; }
    echo "$def" > "$T/default"
    for v in "$@"; do mkjvm "$v"; done
    DISTRO_FAMILY=$fam FEDHUB_ROOT=$T
    fh_hub_java
    echo "default now $(cat "$T/default")"
  ' _ "$T" "$fam" "$def" "$@"
  cat "$T/calls" 2>/dev/null; rm -f "$T/calls"; rm -rf "$T/jvm"
}

jar 17 "$T"
out=$(bash -c 'source "'"$REPO"'/lib/fedhub.sh" >/dev/null 2>&1; as_root(){ "$@"; }; FEDHUB_ROOT=$1; fh_hub_java_need' _ "$T")
has "$out" 17 "a 5.8 jar (class 61) needs Java 17"
jar 25 "$T"
out=$(bash -c 'source "'"$REPO"'/lib/fedhub.sh" >/dev/null 2>&1; as_root(){ "$@"; }; FEDHUB_ROOT=$1; fh_hub_java_need' _ "$T")
has "$out" 25 "a 5.9 jar (class 69) needs Java 25"
out=$(bash -c 'source "'"$REPO"'/lib/fedhub.sh" >/dev/null 2>&1; as_root(){ "$@"; }; FEDHUB_ROOT=$1/none; fh_hub_java_need' _ "$T")
has "$out" 17 "no jars: Java 17"

out=$(run rhel 17 17)
has "$out" "pkg_install java-25-openjdk-headless" "5.9 on Rocky with Java 17: installs java-25-openjdk-headless"
has "$out" "as_root alternatives --set java" "  ... and makes it the default"
has "$out" "default now 25" "  ... so java is 25"
out=$(run debian 17 17)
has "$out" "pkg_install openjdk-25-jre-headless" "5.9 on Ubuntu: installs openjdk-25-jre-headless"
has "$out" "update-alternatives --set java" "  ... with update-alternatives"
out=$(run rhel 17 17 25)
case "$out" in *pkg_install*) bad "Java 25 already installed (offline bundle): nothing installed" ;; *) ok_ ;; esac
has "$out" "default now 25" "  ... it is only made the default"
out=$(run rhel 25 25)
has "$out" "ok: Java 25" "default already 25: nothing to do"

jar 17 "$T"
out=$(run rhel 25 17 25)
has "$out" "default now 17" "5.8 with both installed and 25 the default: back to 17"
out=$(run rhel 21 21)
has "$out" "ok: Java 21" "5.8 with only a newer Java: kept"

echo "fedhub-java-unit: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
