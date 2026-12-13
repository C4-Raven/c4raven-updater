#!/usr/bin/env bash
# Single-quoted bash -c snippets take their arguments positionally on purpose.
# shellcheck disable=SC2016,SC2015,SC2088
# Tests for install-fedhub.sh and the Federation Hub step of the updater,
# without root, Docker, MongoDB or a real Federation Hub: every system command
# it uses (sudo, systemctl, apt-get, dpkg-*, docker, dnf, java, ss, ufw, ...)
# is a stub on PATH, and every path points into a temporary directory.
#
#   bash tests/fedhub-unit.sh            # all tests
#   bash tests/fedhub-unit.sh deb_e2e    # tests whose name matches
#
# Safe on a live server: it refuses to run unless `sudo` resolves to its own
# stub, and nothing it runs touches /opt, /etc or /var.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ME=$(id -un)
FILTER="${1:-}"
RESULTS=$(mktemp "${TMPDIR:-/tmp}/fedhub-results.XXXXXX")

# ---- fixture -----------------------------------------------------------------------
new_env() {
  T=$(mktemp -d "${TMPDIR:-/tmp}/fedhub-test.XXXXXX")
  S=$T/shims; ST=$T/state; L=$T/log
  mkdir -p "$S" "$ST/active" "$ST/enabled" "$ST/docker/images" "$ST/docker/networks" "$ST/docker/containers" \
           "$L" "$T/home/Downloads" "$T/systemd" "$T/systemd-lib" "$T/optbin" "$T/etc"
  write_shims
  export PATH="$S:$PATH" TMPDIR=$T HOME=$T/home
  unset SUDO_USER RAVEN_UPDATER_LOCKED RAVEN_FEDHUB_ARTIFACT RAVEN_FEDHUB_DEB RAVEN_DOMAIN RAVEN_FEDHUB_SKIP RAVEN_VENV
  export ST L T
  export FEDHUB_ROOT=$T/opt/tak/federation-hub FEDHUB_TAK_USER=$ME FEDHUB_ROOT_OWNER=$ME
  export FEDHUB_DOCKER_BASE=$T/opt/fedhub-docker FEDHUB_DOCKER_DB_DIR=$T/var/lib/fedhub-docker-mongodb
  export SYSTEMD_DIR=$T/systemd SYSTEMD_LIB_DIRS=$T/systemd-lib MONGOD_CONF=$T/etc/mongod.conf
  export APT_SOURCES_DIR=$T/etc/apt KEYRING_DIR=$T/keyrings YUM_REPOS_DIR=$T/etc/yum.repos.d RPM_GPG_DIR=$T/rpm-gpg
  export FEDHUB_MONGOD_BIN=fake-mongod FEDHUB_WAIT_SECS=4 FEDHUB_MONGO_SETTLE_SECS=0 FEDHUB_TTY=$T/no-tty
  export RAVEN_USER=$ME RAVEN_HOME=$T/raven RAVEN_ASSUME_SYSTEMD=1 NO_COLOR=1 RETRY_ATTEMPTS=1
  export OS_RELEASE=$T/os-release RAVEN_FIREWALL_RECORD=$T/fw-record FEDHUB_MONGOD_LOG=$T/var/log/mongod.log
  unset RAVEN_FIREWALL_REOPEN
  printf 'flags\t\t: fpu sse2 avx avx2\n' > "$T/cpuinfo"
  unset RAVEN_FEDHUB_ENGINE RAVEN_FEDHUB_IMAGES RAVEN_OFFLINE_INSTALL
  export FEDHUB_MONGO44_BASE=$T/var/lib/fedhub-mongodb44 FEDHUB_MONGO_DATA=$T/var/lib/mongodb FH_PODMAN_HELPERS=$T/podman-helpers
  mkdir -p "$ST/docker/images/localhost" "$T/podman-helpers"; touch "$T/podman-helpers/aardvark-dns"; chmod +x "$T/podman-helpers/aardvark-dns"
  export FH_CPUINFO=$T/cpuinfo FH_KERNEL_RELEASE=6.8.0-50-generic FH_VERSION_SIGNATURE=$T/no-version-signature
  set_os ubuntu noble
  [ "$(command -v sudo)" = "$S/sudo" ] || { echo "sudo is not the stub; refusing to run"; exit 1; }
  make_raven
  cd "$T" || exit 1
}
set_os() {  # set_os ID CODENAME [ID_LIKE]
  printf 'ID=%s\nVERSION_CODENAME=%s\nID_LIKE="%s"\n' "$1" "$2" "${3:-}" > "$OS_RELEASE"
}

make_raven() {
  local r=$RAVEN_HOME
  mkdir -p "$r/data/logs" "$r/c4raven-server/.venv/bin"
  ln -s "$(command -v python3)" "$r/c4raven-server/.venv/bin/python"
  printf '#!/bin/sh\nexit 0\n' > "$r/c4raven-server/.venv/bin/fedhub_bridge"; chmod +x "$r/c4raven-server/.venv/bin/fedhub_bridge"
  # What generate-config writes: every RAVEN_FEDHUB_* key with the defaults.
  cat > "$r/data/config.yml" <<'EOF'
RAVEN_FEDHUB_API_ADDRESS: https://tak.c4raven.net:9100/api
RAVEN_FEDHUB_BROKER_ADDRESS: tak.c4raven.net:9102
RAVEN_FEDHUB_CLIENT_CERT: /opt/tak/federation-hub/certs/files/fedhub-admin.pem
RAVEN_FEDHUB_ENABLE: true
RAVEN_MEDIAMTX_TOKEN: keepme
SECRET_KEY: s3cret
SQLALCHEMY_DATABASE_URI: postgresql+psycopg://raven:pw@127.0.0.1/raven
EOF
  printf 'RAVEN_DATA_FOLDER=%s\nRAVEN_FEDHUB_ENABLE=False\nRAVEN_MEDIAMTX_ENABLE=True\n' "$r/data" > "$r/.raven-secrets.env"
  chmod 600 "$r/.raven-secrets.env"
  printf 'RAVEN_DOMAIN=\n' > "$r/.install-answers"
  touch "$T/systemd/raven.service"
}

# The tree a Federation Hub release unpacks to (federation-hub/ under DIR).
make_fh_tree() {
  local fh=$1 docker=${2:-0}
  mkdir -p "$fh/certs" "$fh/configs" "$fh/scripts/db" "$fh/jars"
  touch "$fh/jars/federation-hub-broker.jar" "$fh/jars/federation-hub-manager.jar"
  cat > "$fh/certs/makeRootCa.sh" <<'EOF'
#!/bin/bash
[ -n "$CAPASS" ] && [ -n "$STATE" ] && [ -n "$ORGANIZATIONAL_UNIT" ] || { echo "metadata not set" >&2; exit 1; }
mkdir -p files && cd files
[ -e ca.pem ] && { echo "ca.pem file already exists!" >&2; exit 1; }
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca-do-not-share.key -days 30 -out ca.pem \
  -subj "/C=${COUNTRY:-WW}/ST=$STATE/L=$CITY/O=$ORGANIZATION/OU=$ORGANIZATIONAL_UNIT/CN=${2:-TAK-CA}" 2>/dev/null || exit 1
echo jks > truststore-root.jks; echo jks > fed-truststore.jks
echo "makeRootCa $*" >> "$L/calls"
EOF
  cat > "$fh/certs/makeCert.sh" <<'EOF'
#!/bin/bash
[ -n "$PASS" ] && [ -n "$STATE" ] || { echo "metadata not set" >&2; exit 1; }
cd files || exit 1
[ -e ca.pem ] || exit 1
openssl genrsa -aes256 -passout env:PASS -out "$2.key" 2048 2>/dev/null || exit 1
openssl req -new -key "$2.key" -passin env:PASS -subj "/CN=$2" -out "$2.csr" 2>/dev/null || exit 1
ext="extendedKeyUsage=clientAuth"; [ "$1" = server ] && ext="extendedKeyUsage=clientAuth,serverAuth\nsubjectAltName=DNS:$2"
[ -w ../config.cfg ] || [ ! -e ../config.cfg ] || ext="extendedKeyUsage=clientAuth,serverAuth"   # 5.9: a read-only config.cfg loses the SAN
openssl x509 -req -in "$2.csr" -CA ca.pem -CAkey ca-do-not-share.key -CAcreateserial -days 30 -extfile <(printf "$ext\n") -out "$2.pem" 2>/dev/null || exit 1
echo jks > "$2.jks"; echo "p12 $2 $(date +%s%N)" > "$2.p12"
echo "makeCert $*" >> "$L/calls"
EOF
  chmod +x "$fh/certs/makeRootCa.sh" "$fh/certs/makeCert.sh"
  {
    echo 'keystoreType: JKS'
    echo 'keystoreFile: /opt/tak/federation-hub/certs/files/takserver.jks'
    echo 'keystorePassword: atakatak'
    echo 'truststoreFile: /opt/tak/federation-hub/certs/files/fed-truststore.jks'
    echo 'truststorePassword: atakatak'
    echo 'caFile: /opt/tak/federation-hub/certs/files/ca.pem'
    echo 'v1Enabled: false'
    echo 'v2Enabled: true'
    echo '# a comment that must survive'
    if [ "$docker" = 1 ]; then echo 'dbUsername: martiuser'; echo 'dbPassword: '; echo 'dbHost: localhost'; fi
  } > "$fh/configs/federation-hub-broker.yml"
  cat > "$fh/configs/federation-hub-ui.yml" <<'EOF'
keystoreType: JKS
keystoreFile: /opt/tak/federation-hub/certs/files/takserver.jks
keystorePassword: atakatak
truststoreFile: /opt/tak/federation-hub/certs/files/truststore-root.jks
truststorePassword: atakatak
keyAlias: takserver
port: 9100
EOF
  cat > "$fh/scripts/federation-hub-ui.sh" <<'EOF'
#!/bin/bash
export FEDERATION_HUB=/opt/tak/federation-hub
export JDK_JAVA_OPTIONS="-Dio.netty.tmpdir=${FEDERATION_HUB}/jetty-temp -DIGNITE_UPDATE_NOTIFIER=false"
java -jar ${FEDERATION_HUB}/jars/federation-hub-ui.war "$@"
EOF
  cat > "$fh/scripts/db/configure.sh" <<'EOF'
#!/bin/sh
echo "db.createUser({user: 'martiuser', pwd: 'TOPSECRETPW', roles: []})"
grep -q '^dbUsername:' "$FEDHUB_ROOT/configs/federation-hub-broker.yml" || echo "dbUsername: martiuser" >> "$FEDHUB_ROOT/configs/federation-hub-broker.yml"
echo "dbPassword: generatedpw" >> "$FEDHUB_ROOT/configs/federation-hub-broker.yml"
printf 'security:\n  authorization: "enabled"\n' > "$MONGOD_CONF"
echo configure >> "$L/calls"
EOF
  chmod +x "$fh/scripts/db/configure.sh" "$fh/scripts/federation-hub-ui.sh"
}

make_deb() {  # make_deb DIR VERSION -> path
  mkdir -p "$1"
  printf 'fake deb\n' > "$1/takserver-fed-hub_${2}_all.deb"
  printf '%s' "$1/takserver-fed-hub_${2}_all.deb"
}
# A stand-in for TAK.gov's rpm: the rpm lead's magic, then the header fields
# the rpm stub answers.
make_rpm() {  # make_rpm DIR VERSION-RELEASE [NAME [FILE NAME]] -> path
  local f="$1/${4:-takserver-fed-hub-$2.noarch.rpm}"
  mkdir -p "$1"
  printf '\xed\xab\xee\xdb\nNAME=%s\nVERSION=%s\nRELEASE=%s\n' "${3:-takserver-fed-hub}" "${2%%-*}" "${2#*-}" > "$f"
  printf '%s' "$f"
}
make_zip() {  # make_zip PATH VERSION
  local src=$T/zipsrc/fedhub-docker-$2
  rm -rf "$T/zipsrc"; mkdir -p "$src/docker" "$src/tak"
  echo "$2" > "$src/tak/version.txt"
  echo "FROM scratch" > "$src/docker/Dockerfile.fedhub"; echo "FROM scratch" > "$src/docker/Dockerfile.fedhub-db"
  make_fh_tree "$src/tak/federation-hub" 1
  mkdir -p "$(dirname "$1")"
  (cd "$T/zipsrc" && python3 -I -c 'import shutil, sys; shutil.make_archive(sys.argv[1][:-4], "zip", ".", sys.argv[2])' "$1" "fedhub-docker-$2")
}

write_shims() {
  cat > "$S/sudo" <<'EOF'
#!/bin/bash
while [ "$#" -gt 0 ]; do case "$1" in -u) shift 2 ;; -H|-n|-E) shift ;; --) shift; break ;; *) break ;; esac; done
exec "$@"
EOF
  cat > "$S/runuser" <<'EOF'
#!/bin/bash
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done; shift; exec "$@"
EOF
  cat > "$S/getent" <<'EOF'
#!/bin/bash
[ "$1" = passwd ] && [ "$2" = "$(id -un)" ] && { echo "$2:x:$(id -u):$(id -g)::$HOME:/bin/bash"; exit 0; }
exit 2
EOF
  cat > "$S/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$L/systemctl"
q=0; args=()
for a in "$@"; do case "$a" in --quiet|-q|--no-pager) q=1 ;; *) args+=("$a") ;; esac; done
set -- "${args[@]}"
act=$1; shift
now=0; [ "${1:-}" = --now ] && { now=1; shift; }
for u in "$@"; do
  u=${u%.service}
  case "$act" in
    is-active)  [ -e "$ST/active/$u" ] || exit 3 ;;
    is-enabled) [ -e "$ST/enabled/$u" ] || exit 1 ;;
    start|restart) [ -e "$ST/fail-$u" ] && exit 1; touch "$ST/active/$u" ;;
    stop) rm -f "$ST/active/$u" ;;
    enable) touch "$ST/enabled/$u"; [ "$now" = 1 ] && touch "$ST/active/$u" ;;
    cat) [ -e "$SYSTEMD_DIR/$u.service" ] || exit 1 ;;
  esac
done
exit 0
EOF
  printf '#!/bin/bash\necho "journalctl $*" >> "$L/journalctl"\necho "(journal)"\n' > "$S/journalctl"
  cat > "$S/dpkg-query" <<'EOF'
#!/bin/bash
[ -f "$ST/pkg-version" ] || exit 1
printf 'install ok installed|%s' "$(cat "$ST/pkg-version")"
EOF
  cat > "$S/dpkg-deb" <<'EOF'
#!/bin/bash
f=$2; b=${f##*/}
case "$3" in Package) echo takserver-fed-hub ;; Version) v=${b#takserver-fed-hub_}; echo "${v%_all.deb}" ;; esac
EOF
  cat > "$S/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$L/apt"
for a in "$@"; do
  case "$a" in
    /*.deb) . "$T/fixture.sh"; make_fh_tree "$FEDHUB_ROOT"; b=${a##*/}; v=${b#takserver-fed-hub_}; echo "${v%_all.deb}" > "$ST/pkg-version" ;;
    mongodb-org) # like apt: the newest version among the MongoDB sources
                 v=$(cat "$ST/mongod-version" 2>/dev/null || grep -l '^deb' "$APT_SOURCES_DIR"/mongodb-org-*.list 2>/dev/null | sed -n 's/^.*\/mongodb-org-\(.*\)\.list$/\1/p' | sort -V | tail -n 1)
                 printf '#!/bin/sh\n[ "$1" = --version ] && echo "db version v%s.4"\nexit 0\n' "$v" > "$T/shims/fake-mongod"; chmod +x "$T/shims/fake-mongod" ;;
    podman) ln -sf "$T/optbin/docker" "$T/shims/podman" ;;
  esac
done
exit 0
EOF
  cat > "$S/dnf" <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$L/dnf"
case " $* " in *" podman "*) ln -sf "$T/optbin/docker" "$T/shims/podman" ;; esac
exit 0
EOF
  # rpm -qp reads the stand-in made by make_rpm; nothing is installed.
  cat > "$S/rpm" <<'EOF'
#!/bin/bash
case "$1" in
  -qp) f=${!#}
       [ "$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')" = edabeedb ] || exit 1
       tag=${3#%\{}; tag=${tag%\}}; sed -n "s/^$tag=//p" "$f" | tr -d '\n'; exit 0 ;;
  -q)  echo "package ${!#} is not installed"; exit 1 ;;
esac
EOF
  cat > "$S/java" <<'EOF'
#!/bin/bash
if [ "$1" = -version ]; then echo 'openjdk version "17.0.9" 2023-10-17' >&2; exit 0; fi
echo "java $*" >> "$L/calls"
printf 'users:\n- username: "fedhub-admin"\n' > "${FH_AUTH_HOME:-$FEDHUB_ROOT}/authorized_users.yml"
EOF
  cat > "$S/ss" <<'EOF'
#!/bin/bash
echo "State Recv-Q Send-Q Local Address:Port Peer"
[ -e "$ST/ports-down" ] && exit 0
for p in $(cat "$ST/ports-up" 2>/dev/null); do echo "LISTEN 0 50 *:$p *:*"; done
[ -e "$ST/active/federation-hub" ] && for p in 9100 9102; do echo "LISTEN 0 50 *:$p *:*"; done
exit 0
EOF
  printf '#!/bin/bash\n[ "$1" = -I ] && echo "192.0.2.10 2001:db8::1"\n' > "$S/hostname"
  # mongosh: logs in unless the test made MongoDB refuse.
  printf '#!/bin/bash\necho "mongosh $*" >> "$L/mongosh"\ncase "$*" in *ping*) [ -e "$ST/mongo-down" ] && exit 1; exit 0 ;; esac\n[ -e "$ST/mongo-refuse" ] && exit 2\nexit 0\n' > "$S/mongosh"
  cat > "$S/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$L/calls"
case "$*" in *repo.mongodb.org*/Release*) [ -e "$ST/no-release" ] && exit 22 ;; esac
all="$*"; while [ "$#" -gt 0 ]; do [ "$1" = -o ] && { echo "key $all" > "$2"; }; shift; done
EOF
  cat > "$S/gpg" <<'EOF'
#!/bin/bash
# --show-keys: the fingerprint of the MongoDB key curl "downloaded" (its URL is in the file).
case " $* " in
  *" --show-keys "*)
    f=${!#}
    [ -e "$ST/bad-mongo-key" ] && { printf 'pub:-:4096:1:X:1::::::sc:\nfpr:::::::::0000000000000000000000000000000000000000:\n'; exit 0; }
    case "$(cat "$f")" in
      *server-6.0*) p=39BD841E4BE5FB195A65400E6A26B1AE64C3C388 ;;
      *server-7.0*) p=E58830201F7DD82CD808AA84160D26BB1785BA38 ;;
      *server-8.0*) p=4B0752C1BCA238C0B4EE14DC41DE058A4E7DCA05 ;;
      *) p="" ;;
    esac
    [ -z "$p" ] || printf 'pub:-:4096:1:X:1::::::sc:\nfpr:::::::::%s:\nsub:-:4096:1:Y:1::::::e:\nfpr:::::::::1111111111111111111111111111111111111111:\n' "$p"
    # A second key appended to the file.
    [ -e "$ST/extra-mongo-key" ] && printf 'pub:-:4096:1:Z:1::::::sc:\nfpr:::::::::2222222222222222222222222222222222222222:\n'
    exit 0 ;;
esac
while [ "$#" -gt 0 ]; do [ "$1" = -o ] && { echo gpg > "$2"; }; shift; done
EOF
  cat > "$S/ufw" <<'EOF'
#!/bin/bash
echo "ufw $*" >> "$L/ufw"
case "$1" in
  status) [ -e "$ST/ufw-active" ] && echo "Status: active" || echo "Status: inactive"; cat "$ST/ufw-rules" 2>/dev/null ;;
  allow) echo "$2 ALLOW Anywhere" >> "$ST/ufw-rules" ;;
esac
EOF
  printf '#!/bin/bash\necho "firewall-cmd $*" >> "$L/firewall"\nexit 252\n' > "$S/firewall-cmd"
  # docker: state in $ST/docker; exec runs the command with /opt/tak mapped
  # onto the unpacked release.
  cat > "$T/optbin/docker" <<'EOF'
#!/bin/bash
D=$ST/docker
echo "docker $*" >> "$L/docker"
map() { local n=${1#fedhub-}; printf '%s' "$FEDHUB_DOCKER_BASE/$n/tak"; }
case "$1" in
  --version) echo "Docker version 26.1.0" ;;
  info) exit 0 ;;
  network) case "$2" in inspect) [ -e "$D/networks/$3" ] ;; create) touch "$D/networks/$3" ;; esac ;;
  image) [ -e "$D/images/$3" ] ;;
  container) # container inspect [-f fmt] NAME
    n=${!#}; [ -e "$D/containers/$n" ] || exit 1
    [ "$3" = -f ] && cat "$D/containers/$n"; exit 0 ;;
  build) shift; while [ "$#" -gt 0 ]; do [ "$1" = -t ] && touch "$D/images/$2"; shift; done ;;
  run) n=""; while [ "$#" -gt 0 ]; do [ "$1" = --name ] && n=$2; shift; done; echo true > "$D/containers/$n"; echo id ;;
  start) echo true > "$D/containers/$2" ;;
  restart) echo restarted >> "$L/docker-restarts" ;;
  logs) echo "(container log)" ;;
  exec)
    [ "$2" = -i ] && { cat > /dev/null; exit 0; }   # MongoDB 4.4's shell
    n=$2; shift 2; [ "$(cat "$D/containers/$n" 2>/dev/null)" = true ] || exit 1
    m=$(map "$n")
    if [ "$1" = java ]; then FH_AUTH_HOME=$m/federation-hub java "$2" "$3" "${4//\/opt\/tak/$m}"; exit; fi
    if [ "$1" = bash ] && [ "$2" = -c ]; then
      case "$3" in *dev/tcp*) [ -e "$ST/ports-down" ] && exit 1; exit 0 ;; esac
      exec bash -c "${3//\/opt\/tak/$m}"
    fi ;;
esac
EOF
  chmod +x "$S"/* "$T/optbin/docker"
  declare -f make_fh_tree > "$T/fixture.sh"
}

# ---- harness ---------------------------------------------------------------------------
ok_()   { echo "PASS" >> "$RESULTS"; printf '  ok   %s\n' "$1"; }
fail_() { echo "FAIL $CUR: $1" >> "$RESULTS"; printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       | /' | tail -n 30; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }
run_fh() { OUT=$(bash "$REPO/install-fedhub.sh" "$@" 2>&1); RC=$?; }
expect_rc() { if [ "$RC" = "$1" ]; then ok_ "$2 (exit $RC)"; else fail_ "$2: expected exit $1, got $RC" "$OUT"; fi; }
yaml_get() { python3 -I -c 'import sys, yaml; v = (yaml.safe_load(open(sys.argv[1])) or {}).get(sys.argv[2]); print("" if v is None else v)' "$1" "$2"; }
# Source the libraries into the test shell (functions only, nothing runs).
load_libs() {
  # shellcheck disable=SC1091
  . "$REPO/lib/common.sh"; . "$REPO/lib/fedhub.sh"; . "$REPO/lib/fedhub_deb.sh"; . "$REPO/lib/fedhub_docker.sh"; . "$REPO/lib/fedhub_rpm.sh"
}
t() {  # t NAME FUNCTION
  CUR=$1
  [ -n "$FILTER" ] && [[ "$1" != *"$FILTER"* ]] && return 0
  echo "== $1"
  ( new_env; "$2"; cd /; [ "${KEEP:-0}" = 1 ] && echo "   (kept $T)" || rm -rf "$T" ) ; local rc=$?
  [ "$rc" = 0 ] || echo "FAIL $1: test aborted (exit $rc)" >> "$RESULTS"
}

# ---- tests -------------------------------------------------------------------------------
test_skip() {
  local lock=$T/c4raven-updater.lock
  export RAVEN_FEDHUB_SKIP=1
  run_fh; expect_rc 2 "RAVEN_FEDHUB_SKIP=1 exits 2"
  check "says it skipped" grep -q skipped <<< "$OUT"
  check "  ... before the lock (no lock file)" test ! -e "$lock"
  run_fh --artifact /nope; expect_rc 2 "RAVEN_FEDHUB_SKIP=1 wins over --artifact"
  run_fh --check; expect_rc 3 "--check ignores RAVEN_FEDHUB_SKIP (reports not installed)"
  check "--check creates no lock file" test ! -e "$lock"
  unset RAVEN_FEDHUB_SKIP
  RAVEN_FEDHUB_ARTIFACT="" run_fh; expect_rc 2 "RAVEN_FEDHUB_ARTIFACT set but empty skips"
  RAVEN_FEDHUB_DEB="" run_fh; expect_rc 2 "RAVEN_FEDHUB_DEB set but empty skips"
  RAVEN_FEDHUB_ARTIFACT=/nope RAVEN_FEDHUB_DEB="" run_fh; expect_rc 1 "non-empty RAVEN_FEDHUB_ARTIFACT wins over an empty RAVEN_FEDHUB_DEB (used: no such file)"
  RAVEN_FEDHUB_ARTIFACT="" run_fh --artifact /nope; expect_rc 1 "an explicit --artifact overrides an empty RAVEN_FEDHUB_ARTIFACT"
  RAVEN_FEDHUB_ARTIFACT="" run_fh --check; expect_rc 3 "--check ignores an empty RAVEN_FEDHUB_ARTIFACT"
  # --check while update.sh holds the lock: no lock taken, so it still answers.
  OUT=$(flock "$lock" bash "$REPO/install-fedhub.sh" --check 2>&1); RC=$?
  expect_rc 3 "--check works while another process holds the updater lock"
}

test_discovery() {
  load_libs
  local d1 d2 z
  d1=$(make_deb "$HOME/Downloads/Federation hub docs and deb" 5.8-RELEASE9)
  d2=$(make_deb "$HOME/Downloads/Federation hub docs and deb" 5.8-RELEASE75)
  make_zip "$HOME/Downloads/sub dir/takserver-fed-hub-docker-5.8-RELEASE-75.zip" 5.8-RELEASE-75
  make_zip "$HOME/Downloads/FedHub-Docker-5.7-RELEASE-20.zip" 5.7-RELEASE-20
  touch "$HOME/Downloads/fedhub-admin.p12"
  mkdir -p "$HOME/Downloads/a/b/c/d"; make_deb "$HOME/Downloads/a/b/c/d" 9.9-RELEASE1 >/dev/null
  check "finds both forms (spaces in folders), not the .p12, not below depth 3" \
    test "$(fh_find_artifacts | wc -l)" = 4
  DISTRO_FAMILY=debian
  check "Debian: newest .deb by sort -V (RELEASE75 > RELEASE9)" test "$(fh_pick_artifact)" = "$d2"
  DISTRO_FAMILY=rhel
  check "RHEL: only the Docker zip, newest" test "$(fh_pick_artifact)" = "$HOME/Downloads/sub dir/takserver-fed-hub-docker-5.8-RELEASE-75.zip"
  rm -f "$d1" "$d2"; DISTRO_FAMILY=debian
  check "Debian without a .deb falls back to the zip" test "$(fh_pick_artifact)" = "$HOME/Downloads/sub dir/takserver-fed-hub-docker-5.8-RELEASE-75.zip"
  z="$HOME/Downloads/sub dir/takserver-fed-hub-docker-5.8-RELEASE-75.zip"
  check "zip recognised by content" test "$(fh_artifact_kind "$z")" = zip
  printf 'not a zip' > "$T/other.zip"
  check "random zip rejected" test -z "$(fh_artifact_kind "$T/other.zip")"
  check "clean: double quotes" test "$(fh_clean_path "  \"/a b/c.deb\" ")" = "/a b/c.deb"
  check "clean: single quotes" test "$(fh_clean_path "'/a b/c.deb'")" = "/a b/c.deb"
  check "clean: escaped spaces" test "$(fh_clean_path '/a\ b/c.deb')" = "/a b/c.deb"
  check "clean: ~ expands to the user's home" test "$(fh_clean_path '~/Downloads/x.deb')" = "$HOME/Downloads/x.deb"
  check "clean: ~user" test "$(fh_clean_path "~$ME/x")" = "$HOME/x"
}

test_discovery_rpm() {
  load_libs
  local r1 r2 d z f
  r1=$(make_rpm "$HOME/Downloads/fedhub" 5.8-RELEASE92)
  r2=$(make_rpm "$HOME/Downloads/fedhub" 5.8-RELEASE104)
  d=$(make_deb "$HOME/Downloads" 5.8-RELEASE200)
  z="$HOME/Downloads/takserver-fed-hub-docker-5.8-RELEASE-300.zip"; make_zip "$z" 5.8-RELEASE-300
  check "finds the .rpm too" test "$(fh_find_artifacts | grep -c '\.rpm$')" = 2
  DISTRO_FAMILY=rhel
  check "RHEL: the newest .rpm, before the zip and a newer .deb" test "$(fh_pick_artifact)" = "$r2"
  check "rpm recognised by its package name" test "$(fh_artifact_kind "$r2")" = rpm
  f=$(make_rpm "$T/x" 1.0-1 takserver-fed-hub hub.rpm)
  check "  ... whatever the file is called" test "$(fh_artifact_kind "$f")" = rpm
  f=$(make_rpm "$T/x" 5.8-1 takserver takserver-fed-hub-other.rpm)
  check "  ... another package with a fed-hub name: rejected" test -z "$(fh_artifact_kind "$f")"
  printf 'not an rpm' > "$T/x/takserver-fed-hub-9.rpm"
  check "  ... not an rpm at all: rejected" test -z "$(fh_artifact_kind "$T/x/takserver-fed-hub-9.rpm")"
  # Without rpm (a Debian box): the file name and the magic.
  mv "$S/rpm" "$T/rpm.off"
  if ! command -v rpm >/dev/null 2>&1; then
    check "no rpm tool: *fed*hub*.rpm with the magic" test "$(fh_artifact_kind "$r2")" = rpm
    check "  ... renamed: not recognised" test -z "$(fh_artifact_kind "$T/x/hub.rpm")"
    check "  ... no magic: not recognised" test -z "$(fh_artifact_kind "$T/x/takserver-fed-hub-9.rpm")"
  fi
  mv "$T/rpm.off" "$S/rpm"
  rm -f "$r1" "$r2"
  check "RHEL without an .rpm: the zip, never the .deb" test "$(fh_pick_artifact)" = "$z"
  rm -f "$z"
  check "RHEL with only a .deb: nothing picked" test -z "$(fh_pick_artifact)"
  check "  ... but it is named as the wrong package" test "$(fh_wrong_package)" = "$d"
  check "  ... 'download the .rpm'" grep -q "Ubuntu/Debian package.*download the .rpm (or the Docker .zip)" <<< "$(fh_wrong_package_why "$d")"
  rm -f "$d"; r1=$(make_rpm "$HOME/Downloads" 5.8-RELEASE92)
  DISTRO_FAMILY=debian
  check "Debian with only an .rpm: nothing picked" test -z "$(fh_pick_artifact)"
  check "  ... named as the Rocky/RHEL package, 'download the .deb'" grep -q "Rocky/Alma/RHEL package.*download the .deb (or the Docker .zip)" <<< "$(fh_wrong_package_why "$(fh_wrong_package)")"
}

test_discovery_sudo_home() {
  # Under sudo HOME is root's; the invoking user's ~/Downloads is searched.
  local r
  r=$(make_rpm "$HOME/Downloads" 5.8-RELEASE104)
  mkdir -p "$T/roothome"
  printf '#!/bin/bash\n[ "$1" = passwd ] && [ "$2" = someone ] && { echo "someone:x:1:1::%s:/bin/bash"; exit 0; }\nexit 2\n' "$HOME" > "$S/getent"
  set_os rocky 9 "rhel centos fedora"
  check "SUDO_USER's Downloads searched, HOME has none" bash -c '. "$1/lib/common.sh"; . "$1/lib/fedhub.sh"; [ "$(fh_pick_artifact)" = "$2" ]' _ "$REPO" "$r"
  HOME=$T/roothome SUDO_USER=someone check "  ... from root's HOME" bash -c '. "$1/lib/common.sh"; . "$1/lib/fedhub.sh"; [ "$(fh_pick_artifact)" = "$2" ]' _ "$REPO" "$r"
}

test_prompt() {
  local deb out rc
  deb=$(make_deb "$T/elsewhere/with space" 5.8-RELEASE75)
  # Declined the found one (none here), then a bad path, then a quoted one.
  printf '%s\n' "/no/such/file.deb" "'$deb'" > "$T/tty"
  out=$(load_libs; FEDHUB_TTY=$T/tty; fh_choose_artifact; echo "ARTIFACT=$ARTIFACT") ; rc=$?
  check "prompt loop: bad path re-asked, quoted path with spaces accepted" grep -qxF "ARTIFACT=$deb" <<< "$out"
  printf '\n' > "$T/tty"
  out=$(load_libs; FEDHUB_TTY=$T/tty; fh_choose_artifact; echo reached) ; rc=$?
  check "blank answer skips with exit 2" test "$rc" = 2
  printf 'never\n' > "$T/tty"
  out=$(load_libs; FEDHUB_TTY=$T/tty; fh_choose_artifact) ; rc=$?
  check "'never' exits 2" test "$rc" = 2
  check "'never' is remembered, RAVEN_DOMAIN kept" grep -qx 'RAVEN_FEDHUB_DECLINED=1' "$RAVEN_HOME/.install-answers"
  check "answers file keeps RAVEN_DOMAIN" grep -qx 'RAVEN_DOMAIN=' "$RAVEN_HOME/.install-answers"
  FEDHUB_TTY=$T/tty run_fh; expect_rc 2 "declined: a later run skips without asking"
  # Found in Downloads, answered n then gave the found file explicitly.
  rm -f "$RAVEN_HOME/.install-answers"
  deb=$(make_deb "$HOME/Downloads" 5.8-RELEASE75)
  printf 'y\n' > "$T/tty"
  out=$(load_libs; FEDHUB_TTY=$T/tty; fh_choose_artifact; echo "ARTIFACT=$ARTIFACT")
  check "found file offered and accepted with y" grep -qxF "ARTIFACT=$deb" <<< "$out"
  # No terminal: never prompts.
  run_fh < /dev/null; expect_rc 2 "no tty + found file + no --yes: exit 2 without prompting"
  check "  ... and names the file" grep -qF "$deb" <<< "$OUT"
  rm -f "$deb"
  run_fh < /dev/null; expect_rc 2 "no tty + nothing found: exit 2"
}

test_mode() {
  local out rc
  out=$(load_libs; DISTRO_FAMILY=debian; ARTIFACT=x.deb; fh_mode_for deb; echo "$MODE"); check ".deb on Debian -> deb mode" test "$out" = deb
  out=$(load_libs; DISTRO_FAMILY=rhel; ARTIFACT=x.zip; fh_mode_for zip; echo "$MODE"); check ".zip on RHEL -> docker mode" test "$out" = docker
  out=$(load_libs; DISTRO_FAMILY=debian; ARTIFACT=x.zip; fh_mode_for zip; echo "$MODE"); check ".zip on Debian -> docker mode" test "$out" = docker
  out=$(load_libs; DISTRO_FAMILY=rhel; ARTIFACT=x.deb; fh_mode_for deb 2>&1); rc=$?
  check ".deb on RHEL is refused" test "$rc" = 1
  check "  ... suggesting the Docker zip" grep -q "Docker release" <<< "$out"
  check "  ... and the .rpm" grep -q "download the .rpm" <<< "$out"
  out=$(load_libs; DISTRO_FAMILY=rhel; ARTIFACT=x.rpm; fh_mode_for rpm; echo "$MODE"); check ".rpm on RHEL -> rpm mode" test "$out" = rpm
  out=$(load_libs; DISTRO_FAMILY=debian; ARTIFACT=x.rpm; fh_mode_for rpm 2>&1); rc=$?
  check ".rpm on Debian is refused" test "$rc" = 1
  check "  ... 'download the .deb'" grep -q "Rocky/Alma/RHEL package.*download the .deb" <<< "$out"
  local rpm; rpm=$(make_rpm "$T/r" 5.8-RELEASE104)
  run_fh --artifact "$rpm" --host h.example; expect_rc 1 "install-fedhub.sh refuses an .rpm on Ubuntu"
  check "  ... nothing installed" test ! -e "$L/apt"
  set_os rocky 9 "rhel centos fedora"
  local deb; deb=$(make_deb "$T/d" 5.8-RELEASE75)
  run_fh --artifact "$deb" --host h.example; expect_rc 1 "install-fedhub.sh refuses a .deb on Rocky"
  check "  ... 'this is the Ubuntu package; download the .rpm'" grep -q "Ubuntu/Debian package.*download the .rpm" <<< "$OUT"
  # Only the .deb in Downloads on Rocky, no terminal: says why it isn't used.
  mv "$deb" "$HOME/Downloads/"
  run_fh < /dev/null; expect_rc 2 "Rocky, only a .deb in Downloads: skipped"
  check "  ... explains the .deb is the Ubuntu package" grep -q "is the Ubuntu/Debian package" <<< "$OUT"
  check "  ... asks for the .rpm or Docker .zip" grep -q "the .rpm or Docker .zip" <<< "$OUT"
}

test_mongo_repo() {
  load_libs
  set_os ubuntu jammy;  check "jammy -> 7.0 jammy"  test "$(fh_mongo_repo)" = "$(printf '7.0\tubuntu jammy/mongodb-org/7.0 multiverse')"
  set_os ubuntu noble;  check "noble -> 8.0 noble"  test "$(fh_mongo_repo)" = "$(printf '8.0\tubuntu noble/mongodb-org/8.0 multiverse')"
  set_os ubuntu questing; check "newer Ubuntu -> 8.0 noble" test "$(fh_mongo_repo)" = "$(printf '8.0\tubuntu noble/mongodb-org/8.0 multiverse')"
  set_os debian bookworm; check "bookworm -> 7.0 debian main" test "$(fh_mongo_repo)" = "$(printf '7.0\tdebian bookworm/mongodb-org/7.0 main')"
  set_os debian trixie; check "unknown Debian -> bookworm" test "$(fh_mongo_repo)" = "$(printf '7.0\tdebian bookworm/mongodb-org/7.0 main')"
}

deb_install() {
  touch "$ST/ufw-active"
  DEB=$(make_deb "$HOME/Downloads/Federation hub docs and deb" 5.8-RELEASE75)
  run_fh --artifact "$DEB" --host fh.example.test
}

test_deb_e2e() {
  deb_install; expect_rc 0 "deb install from a path with spaces"
  local c=$RAVEN_HOME/data/config.yml f=$FEDHUB_ROOT/certs/files fhd=$RAVEN_HOME/data/fedhub
  check "MongoDB repo written for noble" grep -q 'noble/mongodb-org/8.0' "$APT_SOURCES_DIR/mongodb-org-8.0.list"
  check "apt-get installed the .deb as one absolute argument" grep -qF "$DEB" "$L/apt"
  check "configure.sh ran" grep -qx configure "$L/calls"
  check "the Mongo password from configure.sh was hidden" bash -c '! grep -q TOPSECRETPW <<< "$1"' _ "$OUT"
  check "passwords file 0600" test "$(stat -c %a "$FEDHUB_ROOT/certs/.fedhub-cert-passwords")" = 600
  check "CA named C4Raven-FedHub-CA" grep -q 'makeRootCa --ca-name C4Raven-FedHub-CA' "$L/calls"
  check "server cert for the host" test -s "$f/fh.example.test.jks"
  check "unencrypted keys for both clients, 0600" bash -c 'for k in fedhub-admin raven-federate; do [ "$(stat -c %a "$1/$k-unencrypted.key")" = 600 ] && grep -q "BEGIN PRIVATE KEY" "$1/$k-unencrypted.key" || exit 1; done' _ "$f"
  local b=$FEDHUB_ROOT/configs/federation-hub-broker.yml u=$FEDHUB_ROOT/configs/federation-hub-ui.yml
  check "broker keystore" grep -qx "keystoreFile: \"$f/fh.example.test.jks\"" "$b"
  check "broker password replaced" bash -c '! grep -q "keystorePassword: atakatak" "$1"' _ "$b"
  check "broker comment kept" grep -q 'a comment that must survive' "$b"
  check "ui keyAlias = host" grep -qx 'keyAlias: "fh.example.test"' "$u"
  check "ui truststore" grep -qx "truststoreFile: \"$f/truststore-root.jks\"" "$u"
  check "UI port fix" grep -q -- '-DIGNITE_UPDATE_NOTIFIER=false -Dserver.port=9105 -Dserver.address=127.0.0.1"' "$FEDHUB_ROOT/scripts/federation-hub-ui.sh"
  check "federation-hub.service written" grep -q "WorkingDirectory=$FEDHUB_ROOT/scripts" "$SYSTEMD_DIR/federation-hub.service"
  check "admin authorised with the manager jar" grep -q "federation-hub-manager.jar $f/fedhub-admin.pem" "$L/calls"
  check "federation-hub enabled + started" test -e "$ST/active/federation-hub"
  check "copied certs dir 0700" test "$(stat -c %a "$fhd")" = 700
  check "copied keys 0600" test "$(stat -c %a "$fhd/raven-federate-unencrypted.key")" = 600
  check "config: API address" test "$(yaml_get "$c" RAVEN_FEDHUB_API_ADDRESS)" = "https://fh.example.test:9100/api"
  check "config: broker address" test "$(yaml_get "$c" RAVEN_FEDHUB_BROKER_ADDRESS)" = "fh.example.test:9102"
  check "config: client cert copy" test "$(yaml_get "$c" RAVEN_FEDHUB_CLIENT_CERT)" = "$fhd/fedhub-admin.pem"
  check "config: federate key copy" test "$(yaml_get "$c" RAVEN_FEDHUB_FEDERATE_KEY)" = "$fhd/raven-federate-unencrypted.key"
  check "config: CA bundle = hub CA" test "$(yaml_get "$c" RAVEN_FEDHUB_CA_BUNDLE)" = "$fhd/ca.pem"
  check "config: ENABLE is a boolean true" test "$(yaml_get "$c" RAVEN_FEDHUB_ENABLE)" = True
  check "config: other keys preserved" bash -c '[ "$(python3 -c "import yaml,sys; c=yaml.safe_load(open(sys.argv[1])); print(c[\"SECRET_KEY\"], c[\"RAVEN_MEDIAMTX_TOKEN\"], c[\"SQLALCHEMY_DATABASE_URI\"])" "$1")" = "s3cret keepme postgresql+psycopg://raven:pw@127.0.0.1/raven" ]' _ "$c"
  check "config.yml backup kept" compgen -G "$c.bak-*" >/dev/null
  check "secrets: RAVEN_FEDHUB_ENABLE=True" grep -qx 'RAVEN_FEDHUB_ENABLE=True' "$RAVEN_HOME/.raven-secrets.env"
  check "secrets: still 0600" test "$(stat -c %a "$RAVEN_HOME/.raven-secrets.env")" = 600
  check "fedhub_bridge.service from the venv, PartOf raven" bash -c 'grep -q "ExecStart=$1/c4raven-server/.venv/bin/fedhub_bridge" "$2" && grep -q "PartOf=raven.service" "$2" && grep -q "EnvironmentFile=-$1/.raven-secrets.env" "$2"' _ "$RAVEN_HOME" "$SYSTEMD_DIR/fedhub_bridge.service"
  check "raven + fedhub_bridge restarted" grep -q 'systemctl restart raven fedhub_bridge' "$L/systemctl"
  check "restart trigger: path unit watches DATA/run/restart-fedhub-bridge" grep -qx "PathChanged=$RAVEN_HOME/data/run/restart-fedhub-bridge" "$SYSTEMD_DIR/fedhub_bridge-restart.path"
  check "restart trigger: service resets and restarts the bridge" bash -c 'grep -q "^ExecStart=-.*systemctl reset-failed fedhub_bridge.service$" "$1" && grep -q "^ExecStart=.*systemctl restart fedhub_bridge.service$" "$1"' _ "$SYSTEMD_DIR/fedhub_bridge-restart.service"
  check "restart trigger: path unit enabled + started" test -e "$ST/active/fedhub_bridge-restart.path" -a -e "$ST/enabled/fedhub_bridge-restart.path"
  check "restart trigger: run dir belongs to the app user" test "$(stat -c %U "$RAVEN_HOME/data/run")" = "$ME"
  check "ufw allowed 9100-9102" grep -q 'ufw allow 9100:9102/tcp' "$L/ufw"
  check "answers recorded" bash -c 'grep -qx RAVEN_FEDHUB_MODE=deb "$1" && grep -qx RAVEN_FEDHUB_HOST=fh.example.test "$1" && grep -qx RAVEN_FEDHUB_VERSION=5.8-RELEASE75 "$1"' _ "$RAVEN_HOME/.install-answers"
  check "summary names the console, p12 and Users routing" bash -c 'grep -q "https://fh.example.test:9100" <<< "$1" && grep -q fedhub-admin.p12 <<< "$1" && grep -q "Users routing" <<< "$1" && ! grep -q "Fed group" <<< "$1"' _ "$OUT"
  check "summary: nothing is shared until users are routed" bash -c 'grep -q "Nothing is shared until users are routed" <<< "$1" && ! grep -q "Admin -> Groups" <<< "$1"' _ "$OUT"
  check "summary says connected" grep -q "Raven is connected to it" <<< "$OUT"
  # Federation policy: the hub's CA is a CA group in the active policy.
  local pol=$FEDHUB_ROOT/ui_generated_policy.json uid
  uid=$(load_libs; fh_set_context deb; fh_ca_group_uid)
  check "CA group uid = RFC2253 subject + sha256 of the DER" bash -c '[[ "$1" =~ ^CN=C4Raven-FedHub-CA,OU=C4Raven-FedHub,.*-[0-9a-f]{64}$ ]]' _ "$uid"
  check "active policy has the hub's CA as an enabled FederationGroup" python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert any(e["type"]=="FederationGroup" and e["name"]==sys.argv[2] and e["config"]["enabled"] for e in d["policy"]["entities"]); assert d["version"]=="v3" and d["name"]=="C4Raven"' "$pol" "$uid"
  check "stored copy policies/C4Raven.json written" cmp -s "$pol" "$FEDHUB_ROOT/policies/C4Raven.json"
  check "clientTimeoutTime: 3600 (plain number)" grep -qx 'clientTimeoutTime: 3600' "$b"
  check "password-holding configs and their backups 0600" bash -c 'for f in "$1"/configs/federation-hub-broker.yml* "$1"/configs/federation-hub-ui.yml*; do [ "$(stat -c %a "$f")" = 600 ] || { echo "$f"; exit 1; }; done' _ "$FEDHUB_ROOT"
  check "admin .p12 copied, 0600" bash -c '[ "$(stat -c %a "$1/fedhub-admin.p12")" = 600 ] && cmp -s "$1/fedhub-admin.p12" "$2/fedhub-admin.p12"' _ "$fhd" "$f"
  check "p12 password file: PASS alone on one line, 0600" bash -c '[ "$(stat -c %a "$1")" = 600 ] && [ "$(wc -l < "$1")" = 1 ] && [ "$(cat "$1")" = "$(sed -n "s/^PASS=//p" "$2")" ]' _ "$fhd/fedhub-admin.p12.password" "$FEDHUB_ROOT/certs/.fedhub-cert-passwords"
  check "config: RAVEN_FEDHUB_ADMIN_P12(_PASSWORD_FILE)" bash -c '[ "$1" = "$3/fedhub-admin.p12" ] && [ "$2" = "$3/fedhub-admin.p12.password" ]' _ "$(yaml_get "$c" RAVEN_FEDHUB_ADMIN_P12)" "$(yaml_get "$c" RAVEN_FEDHUB_ADMIN_P12_PASSWORD_FILE)" "$fhd"
  check "config: FEDERATE_ENABLE true" test "$(yaml_get "$c" RAVEN_FEDHUB_FEDERATE_ENABLE)" = True
  check "no password from the passwords file in the output" bash -c '! grep -qf <(sed -n "s/^C\{0,1\}A\{0,1\}PASS=//p" "$2") <<< "$1"' _ "$OUT" "$FEDHUB_ROOT/certs/.fedhub-cert-passwords"

  # ---- idempotent re-run ----
  local sum_before sum_after
  sum_before=$(cd "$T" && find opt raven systemd etc -type f ! -path '*/logs/*' -print0 | sort -z | xargs -0 md5sum)
  : > "$L/calls"; : > "$L/apt"
  run_fh --host fh.example.test
  expect_rc 0 "re-run without --artifact (resumes from the installed package)"
  check "re-run: nothing reported as fixed" bash -c '! grep -q "fixed:" <<< "$1"' _ "$OUT"
  sum_after=$(cd "$T" && find opt raven systemd etc -type f ! -path '*/logs/*' -print0 | sort -z | xargs -0 md5sum)
  if [ "$sum_before" = "$sum_after" ]; then ok_ "re-run: no file changed"; else fail_ "re-run changed files" "$(diff <(echo "$sum_before") <(echo "$sum_after"))"; fi
  check "re-run: no cert script, apt or jar call" test ! -s "$L/calls" -a ! -s "$L/apt"

  run_fh --check; expect_rc 0 "--check after install"
  check "--check one line" test "$(printf '%s\n' "$OUT" | wc -l)" = 1
  sed -i 's/^RAVEN_FEDHUB_ENABLE: .*/RAVEN_FEDHUB_ENABLE: false/' "$c"
  run_fh --check; expect_rc 4 "--check: ENABLE off -> 4"
  run_fh --yes; expect_rc 0 "--yes repairs the wiring"
  run_fh --check; expect_rc 0 "--check after repair"
  sed -i 's/^RAVEN_FEDHUB_FEDERATE_ENABLE: .*/RAVEN_FEDHUB_FEDERATE_ENABLE: false/' "$c"
  run_fh --check; expect_rc 4 "--check: FEDERATE_ENABLE off -> 4"
  check "  ... names it" grep -q RAVEN_FEDHUB_FEDERATE_ENABLE <<< "$OUT"
  sed -i 's/^RAVEN_FEDHUB_FEDERATE_ENABLE: .*/RAVEN_FEDHUB_FEDERATE_ENABLE: true/' "$c"
  # CA bundle consistency (UI uses the hub's own certificate here).
  sed -i '/^RAVEN_FEDHUB_CA_BUNDLE:/d' "$c"
  run_fh --check; expect_rc 4 "--check: CA_BUNDLE unset while the UI uses the hub's cert -> 4"
  echo "not a cert" > "$T/other-bundle.pem"; echo "RAVEN_FEDHUB_CA_BUNDLE: $T/other-bundle.pem" >> "$c"
  run_fh --check; expect_rc 4 "--check: CA_BUNDLE without the hub CA -> 4"
  run_fh --yes; expect_rc 0 "--yes repairs the CA bundle"
  check "  ... back to the hub CA copy" test "$(yaml_get "$c" RAVEN_FEDHUB_CA_BUNDLE)" = "$fhd/ca.pem"
  # The policy loses the hub's CA group: --check 4, a re-run puts it back and restarts the hub.
  python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["policy"]["entities"]=[]; json.dump(d,open(p,"w"))' "$pol"
  run_fh --check; expect_rc 4 "--check: hub CA missing from the policy -> 4"
  check "  ... says so" grep -q "not a CA group in the active federation policy" <<< "$OUT"
  : > "$L/systemctl"
  run_fh --yes; expect_rc 0 "re-run adds the CA group back"
  check "  ... and restarts federation-hub to load it" grep -q 'systemctl restart federation-hub' "$L/systemctl"
  check "  ... a backup of the policy kept" compgen -G "$pol.bak-*" >/dev/null
  run_fh --check; expect_rc 0 "--check after the policy repair"
  rm "$pol"
  run_fh --check; expect_rc 4 "--check: no active policy -> 4"
  # Config files a package upgrade made 0644 again are restricted on the next run.
  chmod 644 "$b" "$u"
  run_fh --yes; expect_rc 0 "re-run after the modes were reset"
  check "  ... broker/UI config back to 0600" bash -c '[ "$(stat -c %a "$1")" = 600 ] && [ "$(stat -c %a "$2")" = 600 ]' _ "$b" "$u"
  rm "$SYSTEMD_DIR/fedhub_bridge.service"
  run_fh --check; expect_rc 4 "--check: no bridge unit -> 4"
}

test_unencrypted_key_refresh() {
  deb_install; expect_rc 0 "install"
  local f=$FEDHUB_ROOT/certs/files k
  k=$f/fedhub-admin-unencrypted.key
  # A key that doesn't belong to the certificate (e.g. left from an earlier one).
  openssl genrsa -out "$k" 2048 2>/dev/null; chmod 600 "$k"
  touch -d '2 hours ago' "$k"
  run_fh --yes; expect_rc 0 "re-run with a mismatched unencrypted key"
  check "  ... key rewritten to match the certificate" test "$(openssl x509 -in "$f/fedhub-admin.pem" -noout -pubkey)" = "$(openssl pkey -in "$k" -pubout)"
  check "  ... and copied to Raven" cmp -s "$k" "$RAVEN_HOME/data/fedhub/fedhub-admin-unencrypted.key"
  # A .pem newer than its unencrypted key (reissued): rewritten too.
  touch -d '1 hour ago' "$f/raven-federate-unencrypted.key"
  run_fh --yes; expect_rc 0 "re-run with a .pem newer than its unencrypted key"
  check "  ... reported" grep -q "wrote the unencrypted key for raven-federate" <<< "$OUT"
  run_fh --yes
  check "  ... then left alone" bash -c '! grep -q "wrote the unencrypted key" <<< "$1"' _ "$OUT"
}

test_federate_cert_server_use() {
  deb_install; expect_rc 0 "install"
  local f=$FEDHUB_ROOT/certs/files
  check "raven-federate issued as a server certificate (Federation Hub 5.9 wants serverAuth)" grep -qx "makeCert server raven-federate" "$L/calls"
  check "fedhub-admin stays a client certificate" grep -qx "makeCert client fedhub-admin" "$L/calls"
  check "  ... so raven-federate has client and server use" bash -c 'openssl x509 -in "$1" -noout -ext extendedKeyUsage | grep -q "Server Authentication"' _ "$f/raven-federate.pem"
  # One issued client-only by an earlier version: reissued from the same CA.
  ( cd "$f" && rm -f raven-federate.* raven-federate-* && cd .. && L=$L PASS=x STATE=x bash ./makeCert.sh client raven-federate >/dev/null )
  check "  (a client-only raven-federate to start from)" test -s "$f/raven-federate.pem"
  local old; old=$(openssl x509 -in "$f/raven-federate.pem" -noout -fingerprint)
  : > "$L/calls"
  run_fh --yes; expect_rc 0 "re-run with a client-only raven-federate"
  check "  ... reissued for server use" bash -c 'openssl x509 -in "$1" -noout -ext extendedKeyUsage | grep -q "Server Authentication"' _ "$f/raven-federate.pem"
  check "  ... it is a new certificate" test "$(openssl x509 -in "$f/raven-federate.pem" -noout -fingerprint)" != "$old"
  check "  ... the old one kept" bash -c 'ls "$1"/raven-federate.pem.client-only-* >/dev/null' _ "$f"
  check "  ... same CA kept" bash -c '! grep -q makeRootCa "$1"' _ "$L/calls"
  check "  ... said why" grep -q "client-only, which Federation Hub 5.9 refuses" <<< "$OUT"
  check "  ... and Raven gets the new copy" cmp -s "$f/raven-federate.pem" "$RAVEN_HOME/data/fedhub/raven-federate.pem"
  : > "$L/calls"
  run_fh --yes
  check "  ... then left alone" bash -c '! grep -q "makeCert" "$1"' _ "$L/calls"
}

test_server_cert_san() {
  deb_install; expect_rc 0 "install"
  local f=$FEDHUB_ROOT/certs/files c=$FEDHUB_ROOT/certs/config.cfg
  check "the hub's server certificate names the host" bash -c 'openssl x509 -in "$1" -noout -ext subjectAltName | grep -q "DNS:fh.example.test"' _ "$f/fh.example.test.pem"
  # 5.9: config.cfg read-only, and a server certificate issued without its SAN.
  echo "[ server ]" > "$c"; chmod 444 "$c"
  ( cd "$f" && rm -f fh.example.test.* fh.example.test-* && cd .. && L=$L PASS=x STATE=x bash ./makeCert.sh server fh.example.test >/dev/null )
  check "  (a server certificate without SAN to start from)" bash -c '! openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | grep -q DNS:' _ "$f/fh.example.test.pem"
  : > "$L/calls"
  run_fh --yes; expect_rc 0 "re-run with a read-only config.cfg and a SAN-less server certificate"
  check "  ... config.cfg made writable" test -w "$c"
  check "  ... server certificate reissued with its SAN" bash -c 'openssl x509 -in "$1" -noout -ext subjectAltName | grep -q "DNS:fh.example.test"' _ "$f/fh.example.test.pem"
  check "  ... old one kept" bash -c 'ls "$1"/fh.example.test.pem.no-san-* >/dev/null' _ "$f"
  check "  ... same CA" bash -c '! grep -q makeRootCa "$1"' _ "$L/calls"
  check "  ... hub restarted to load it" grep -q "restarted federation-hub" <<< "$OUT"
  : > "$L/calls"
  run_fh --yes
  check "  ... then left alone" bash -c '! grep -q "makeCert" "$1"' _ "$L/calls"
}

test_bridge_restart_units() {
  local out d=$RAVEN_HOME/data
  out=$(load_libs; bridge_restart_units "$SYSTEMD_DIR" "$d" "$ME" 2>&1)
  check "first run installs and enables the trigger" bash -c 'grep -q "fedhub_bridge-restart.path installed" <<< "$1" && [ -e "$2/active/fedhub_bridge-restart.path" ]' _ "$out" "$ST"
  check "  ... with a daemon-reload" grep -q 'systemctl daemon-reload' "$L/systemctl"
  : > "$L/systemctl"
  out=$(load_libs; bridge_restart_units "$SYSTEMD_DIR" "$d" "$ME" 2>&1)
  check "second run: left alone" bash -c 'grep -q "fedhub_bridge-restart.path enabled" <<< "$1" && ! grep -q "daemon-reload\|enable --now" "$2"' _ "$out" "$L/systemctl"
  rm -f "$ST/active/fedhub_bridge-restart.path"
  out=$(load_libs; bridge_restart_units "$SYSTEMD_DIR" "$d" "$ME" 2>&1)
  check "a stopped trigger is started again" test -e "$ST/active/fedhub_bridge-restart.path"
  rm -f "$SYSTEMD_DIR"/fedhub_bridge-restart.*
  out=$(load_libs; HAS_SYSTEMD=0; bridge_restart_units "$SYSTEMD_DIR" "$d" "$ME" 2>&1)
  check "no systemd: nothing written" test ! -e "$SYSTEMD_DIR/fedhub_bridge-restart.path"
  check "update.sh installs it whenever fedhub_bridge exists" grep -q 'bridge_restart_units "${SYSTEMD_DIR:-/etc/systemd/system}" "$RAVEN_DATA_DIR" "$APP_OWNER"' "$REPO/update.sh"
}

test_host_change() {
  deb_install; expect_rc 0 "install for fh.example.test"
  local u=$FEDHUB_ROOT/configs/federation-hub-ui.yml c=$RAVEN_HOME/data/config.yml
  run_fh --host new.example.test; expect_rc 0 "--host changes the host"
  check "UI keystore moved to the new host's (the old one is this hub's, not an admin's)" grep -qx "keystoreFile: \"$FEDHUB_ROOT/certs/files/new.example.test.jks\"" "$u"
  check "UI keyAlias = new host" grep -qx 'keyAlias: "new.example.test"' "$u"
  check "Raven's API address follows" test "$(yaml_get "$c" RAVEN_FEDHUB_API_ADDRESS)" = "https://new.example.test:9100/api"
  # Remembered host beats RAVEN_DOMAIN (install.sh passes it on every run).
  RAVEN_DOMAIN=other.example.test run_fh --yes; expect_rc 0 "re-run with a different RAVEN_DOMAIN"
  check "  ... keeps the remembered host" test "$(yaml_get "$c" RAVEN_FEDHUB_BROKER_ADDRESS)" = "new.example.test:9102"
}

test_resolve_host() {
  local out rc
  printf 'RAVEN_DOMAIN=answers.example\nRAVEN_FEDHUB_HOST=remembered.example\n' > "$RAVEN_HOME/.install-answers"
  out=$(load_libs; FH_HOST_ARG=arg.example RAVEN_DOMAIN=env.example; fh_resolve_host; echo "$HOST")
  check "--host first" test "$out" = arg.example
  out=$(load_libs; FH_HOST_ARG=""; RAVEN_DOMAIN=env.example; fh_resolve_host; echo "$HOST")
  check "then the remembered host (beats RAVEN_DOMAIN)" test "$out" = remembered.example
  printf 'RAVEN_DOMAIN=answers.example\n' > "$RAVEN_HOME/.install-answers"
  out=$(load_libs; FH_HOST_ARG=""; RAVEN_DOMAIN=env.example; fh_resolve_host; echo "$HOST")
  check "then RAVEN_DOMAIN" test "$out" = env.example
  out=$(load_libs; FH_HOST_ARG=""; unset RAVEN_DOMAIN; fh_resolve_host; echo "$HOST")
  check "then the recorded RAVEN_DOMAIN" test "$out" = answers.example
  # Asked, no default IPv4, end of input: dies instead of asking forever.
  printf 'RAVEN_DOMAIN=\n' > "$RAVEN_HOME/.install-answers"
  printf '#!/bin/bash\nexit 0\n' > "$T/shims/hostname"
  : > "$T/tty"
  out=$(load_libs; FEDHUB_TTY=$T/tty; FH_HOST_ARG=""; unset RAVEN_DOMAIN; fh_resolve_host 2>&1); rc=$?
  check "EOF at the host prompt with no default: exit 1, not a loop" test "$rc" = 1
  check "  ... says why" grep -q "end of input" <<< "$out"
}

test_firewall_failure() {
  local out
  touch "$ST/ufw-active"
  printf '#!/bin/bash\ncase "$1" in status) echo "Status: active" ;; allow) exit 1 ;; esac\n' > "$T/shims/ufw"
  out=$(load_libs; set -e; RAVEN_FIREWALL_REOPEN=1 fh_firewall 2>&1; echo reached)
  check "a failing ufw allow only warns (set -e caller continues)" bash -c 'grep -q reached <<< "$1" && grep -q "warn:.*ufw allow" <<< "$1"' _ "$out"
  rm -f "$T/shims/ufw"
  printf '#!/bin/bash\ncase "$1" in --state) exit 0 ;; --reload) exit 1 ;; *) case "$*" in *query-port*) exit 1 ;; esac; exit 0 ;; esac\n' > "$T/shims/firewall-cmd"
  out=$(load_libs; set -e; RAVEN_FIREWALL_REOPEN=1 fh_firewall 2>&1; echo reached)
  check "a failing firewalld reload only warns" bash -c 'grep -q reached <<< "$1" && grep -q "warn:.*firewalld: opening" <<< "$1"' _ "$out"
  check "  ... and records nothing" test ! -e "$RAVEN_FIREWALL_RECORD"
}

test_firewall_record() {
  deb_install; expect_rc 0 "new hub, ufw on"
  check "  ... 9100-9102 allowed" grep -q 'ufw allow 9100:9102/tcp' "$L/ufw"
  check "  ... and recorded" grep -qx '9100-9102/tcp' "$RAVEN_FIREWALL_RECORD"
  rm -f "$ST/ufw-rules"; : > "$L/ufw"     # the admin deletes the rule
  run_fh; expect_rc 0 "re-run after the admin closed 9100-9102"
  check "  ... not reopened" bash -c '! grep -q "ufw allow" "$1"' _ "$L/ufw"
  check "  ... says so, without claiming Raven opened it" bash -c 'grep -q "left closed (found closed by an earlier run, or closed by an admin)" <<< "$1" && ! grep -q "after Raven opened it" <<< "$1"' _ "$OUT"
  RAVEN_FIREWALL_REOPEN=1 run_fh; expect_rc 0 "RAVEN_FIREWALL_REOPEN=1"
  check "  ... reopens it" grep -q 'ufw allow 9100:9102/tcp' "$L/ufw"
  # A hub from before the record (no record, no "open" answer).
  rm -f "$ST/ufw-rules" "$RAVEN_FIREWALL_RECORD"; : > "$L/ufw"
  sed -i '/^RAVEN_FEDHUB_FIREWALL=/d' "$RAVEN_HOME/.install-answers"
  run_fh; expect_rc 0 "an older hub, port closed"
  check "  ... not opened" bash -c '! grep -q "ufw allow" "$1"' _ "$L/ufw"
  check "  ... says it can't tell" grep -q "can't tell whether an admin closed it" <<< "$OUT"
  check "  ... recorded, so it stays closed" grep -qx '9100-9102/tcp' "$RAVEN_FIREWALL_RECORD"
}

test_firewall_new_hub_resumed() {
  # A new hub whose first run stopped before the firewall step: the re-run
  # still opens the ports.
  touch "$ST/ufw-active"
  DEB=$(make_deb "$HOME/Downloads" 5.8-RELEASE75)
  printf 'RAVEN_FEDHUB_FIREWALL=open\n' > "$RAVEN_HOME/.install-answers"
  echo 5.8-RELEASE75 > "$ST/pkg-version"; make_fh_tree "$FEDHUB_ROOT"
  run_fh; expect_rc 0 "resumed new hub"
  check "  ... 9100-9102 allowed" grep -q 'ufw allow 9100:9102/tcp' "$L/ufw"
}

# A database folder as MongoDB VERSION's mongod leaves it: WiredTiger, and a
# diagnostic.data metrics file holding its buildInfo (BSON, as FTDC writes it).
make_mongo_dir() {  # make_mongo_dir DIR [VERSION]
  mkdir -p "$1/diagnostic.data"; touch "$1/WiredTiger"
  [ -n "${2:-}" ] || return 0
  python3 -I -c '
import struct, sys
def cstr(s): return s.encode() + b"\0"
def string(k, v): v = v.encode() + b"\0"; return b"\x02" + cstr(k) + struct.pack("<i", len(v)) + v
def doc(body): return struct.pack("<i", len(body) + 5) + body + b"\0"
bi = doc(string("version", sys.argv[2] + ".14") + string("gitVersion", "0123abcd"))
meta = doc(b"\x03" + cstr("buildInfo") + bi)
sys.stdout.buffer.write(b"\x10type\0\0\0\0\0" + b"\x03" + cstr("doc") + meta)
' "$1" "$2" > "$1/diagnostic.data/metrics.2026-12-01T00-00-00Z-00000"
}

test_db_dir_version() {
  local d=$T/db
  load_libs
  make_mongo_dir "$d" 6.0
  check "the version from diagnostic.data" test "$(fh_db_dir_version "$d")" = 6.0
  make_mongo_dir "$T/db2" 7.0; touch -d '2020-01-01' "$d/diagnostic.data/metrics.2026-12-01T00-00-00Z-00000"
  mv "$T/db2/diagnostic.data/metrics.2026-12-01T00-00-00Z-00000" "$d/diagnostic.data/metrics.2026-12-03T00-00-00Z-00000"
  check "  ... the newest metrics file wins" test "$(fh_db_dir_version "$d")" = 7.0
  rm -rf "$d/diagnostic.data"; echo 8.0 > "$d/.c4raven-mongodb-version"
  check "else the note" test "$(fh_db_dir_version "$d")" = 8.0
  rm "$d/.c4raven-mongodb-version"
  printf '{"t":{"$date":"x"},"s":"I","msg":"Build Info","attr":{"buildInfo":{"version":"6.0.9","gitVersion":"x"}}}\n{"msg":"Build Info","attr":{"buildInfo":{"version":"7.0.2"}}}\n' > "$T/mongod.log"
  check "else the last Build Info line of the log" test "$(fh_db_dir_version "$d" "$T/mongod.log")" = 7.0
  check "else nothing" test -z "$(fh_db_dir_version "$d")"

  # Newest by name, not mtime; metrics.interim and anything not a regular file are skipped.
  d=$T/db3; make_mongo_dir "$d" 6.0; make_mongo_dir "$T/db4" 7.0; make_mongo_dir "$T/db5" 8.0
  M=$d/diagnostic.data
  mv "$T/db4/diagnostic.data/metrics.2026-12-01T00-00-00Z-00000" "$M/metrics.2026-12-04T00-00-00Z-00000"
  touch -d '2020-01-01' "$M/metrics.2026-12-04T00-00-00Z-00000"
  check "the newest file by name wins, whatever its mtime" test "$(fh_db_dir_version "$d")" = 7.0
  cp "$T/db5/diagnostic.data/metrics.2026-12-01T00-00-00Z-00000" "$M/metrics.interim"
  check "  ... metrics.interim is not counted" test "$(fh_db_dir_version "$d")" = 7.0
  ln -s "$T/db5/diagnostic.data/metrics.2026-12-01T00-00-00Z-00000" "$M/metrics.2026-12-05T00-00-00Z-00000"
  check "  ... a symlink is not read" test "$(fh_db_dir_version "$d")" = 7.0
  rm "$M/metrics.2026-12-05T00-00-00Z-00000"; mkfifo "$M/metrics.2026-12-05T00-00-00Z-00000"
  check "  ... nor a FIFO (and it does not hang)" test "$(timeout 20 python3 -I -c "$FH_DB_DIR_VERSION_PY" "$d" .c4raven-mongodb-version)" = 7.0
  rm "$M/metrics.2026-12-05T00-00-00Z-00000"
  echo 8.0 > "$d/.c4raven-mongodb-version"; touch -d '2019-01-01' "$d/.c4raven-mongodb-version"
  check "a note older than the newest metrics file: the metrics win" test "$(fh_db_dir_version "$d")" = 7.0
  touch "$d/.c4raven-mongodb-version"
  check "a note newer than it (a too-new mongod refused the folder): the note wins" test "$(fh_db_dir_version "$d")" = 8.0
  rm "$d/.c4raven-mongodb-version"; echo 8.0 > "$T/elsewhere"; ln -s "$T/elsewhere" "$d/.c4raven-mongodb-version"
  check "  ... but not a symlinked note" test "$(fh_db_dir_version "$d")" = 7.0
}

test_deb_old_database_same_version() {
  make_mongo_dir "$FEDHUB_MONGO_DATA" 8.0
  deb_install; expect_rc 0 "mongod removed, its 8.0 database left: noble gets 8.0"
  check "  ... the 8.0 repository" test -e "$APT_SOURCES_DIR/mongodb-org-8.0.list"
  check "  ... noted in the folder" grep -qx 8.0 "$FEDHUB_MONGO_DATA/.c4raven-mongodb-version"
}

test_deb_old_database_older_version() {
  set_os ubuntu jammy
  make_mongo_dir "$FEDHUB_MONGO_DATA" 6.0
  deb_install; expect_rc 0 "jammy, a MongoDB 6.0 database left: installs 6.0, not 7.0"
  check "  ... the 6.0 repository" grep -q 'jammy/mongodb-org/6.0 multiverse' "$APT_SOURCES_DIR/mongodb-org-6.0.list"
  check "  ... not 7.0's" test ! -e "$APT_SOURCES_DIR/mongodb-org-7.0.list"
  check "  ... its key" grep -q 'pgp.mongodb.com/server-6.0.asc' "$L/calls"
  check "  ... says why" grep -q 'from MongoDB 6.0, so MongoDB 6.0 is installed' <<< "$OUT"
  check "  ... noted in the folder" grep -qx 6.0 "$FEDHUB_MONGO_DATA/.c4raven-mongodb-version"
}

test_deb_old_database_unpublished() {
  make_mongo_dir "$FEDHUB_MONGO_DATA" 6.0; touch "$ST/no-release"
  deb_install; expect_rc 1 "noble, a MongoDB 6.0 database, no 6.0 packages for noble: stops"
  check "  ... says so" grep -q 'publishes no 6.0 packages for this system' <<< "$OUT"
  check "  ... nothing installed" bash -c '! grep -q "mongodb-org\|\.deb" "$1" 2>/dev/null' _ "$L/apt"
}

test_deb_old_database_unknown() {
  make_mongo_dir "$FEDHUB_MONGO_DATA"
  deb_install; expect_rc 0 "a database nothing names the version of: installs what this system gets (as 2.5.24 did)"
  check "  ... with a warning that says how to name it" grep -q "nothing says which MongoDB made it.*$FEDHUB_MONGO_DATA/.c4raven-mongodb-version" <<< "$OUT"
  check "  ... the 8.0 repository" test -e "$APT_SOURCES_DIR/mongodb-org-8.0.list"
}

test_deb_old_database_one_major_below() {
  make_mongo_dir "$FEDHUB_MONGO_DATA" 7.0; touch "$ST/no-release"
  deb_install; expect_rc 0 "noble, a MongoDB 7.0 database, no 7.0 packages for noble: installs 8.0, which opens it"
  check "  ... the 8.0 repository" test -e "$APT_SOURCES_DIR/mongodb-org-8.0.list"
  check "  ... says why" grep -q "publishes no 7.0 packages for this system, so MongoDB 8.0 (the next major version, which opens it) is installed" <<< "$OUT"
  check "  ... and about featureCompatibilityVersion" grep -q "featureCompatibilityVersion 7.0" <<< "$OUT"
}

test_deb_old_database_unpinned_key() {
  set_os ubuntu jammy
  make_mongo_dir "$FEDHUB_MONGO_DATA" 5.0
  deb_install; expect_rc 1 "a MongoDB 5.0 database: 5.0's key has no pinned fingerprint: stops"
  check "  ... says so" grep -q "no pinned fingerprint for MongoDB 5.0's signing key" <<< "$OUT"
  check "  ... no key, no repository" bash -c '! ls "$1"/mongodb-server-* "$2"/mongodb-org-* 2>/dev/null' _ "$KEYRING_DIR" "$APT_SOURCES_DIR"
}

test_deb_old_database_stale_source() {
  set_os ubuntu jammy
  make_mongo_dir "$FEDHUB_MONGO_DATA" 6.0
  mkdir -p "$APT_SOURCES_DIR"; echo 'deb x jammy/mongodb-org/7.0 multiverse' > "$APT_SOURCES_DIR/mongodb-org-7.0.list"
  deb_install; expect_rc 1 "another MongoDB apt source left behind: stops"
  check "  ... names it" grep -q "mongodb-org-7.0.list is another MongoDB apt source" <<< "$OUT"
  check "  ... mongodb-org not installed" bash -c '! grep -qw mongodb-org "$1" 2>/dev/null' _ "$L/apt"
  rm "$APT_SOURCES_DIR/mongodb-org-7.0.list"
  printf 'Types: deb\nURIs: https://repo.mongodb.org/apt/ubuntu\nSuites: jammy/mongodb-org/7.0\n' > "$APT_SOURCES_DIR/mongodb.sources"
  deb_install; expect_rc 1 "a deb822 .sources file for MongoDB, under another name: stops too"
  check "  ... names it" grep -q "mongodb.sources is another MongoDB apt source" <<< "$OUT"
  rm "$APT_SOURCES_DIR/mongodb.sources"; echo 7.0 > "$ST/mongod-version"
  deb_install; expect_rc 1 "apt still brings another version: stops before starting it"
  check "  ... says so" grep -q 'apt installed MongoDB 7.0, but the database' <<< "$OUT"
  check "  ... mongod not started" test ! -e "$ST/active/mongod"
}

test_deb_old_database_unrelated_source() {
  set_os ubuntu jammy
  make_mongo_dir "$FEDHUB_MONGO_DATA" 6.0
  mkdir -p "$APT_SOURCES_DIR"; echo 'deb http://archive.ubuntu.com/ubuntu jammy main' > "$APT_SOURCES_DIR/other.list"
  printf 'Types: deb\nURIs: http://archive.ubuntu.com/ubuntu\n' > "$APT_SOURCES_DIR/ubuntu.sources"
  # Switched off: a commented-out line, a disabled deb822 stanza.
  echo '# deb [ signed-by=/x ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/7.0 multiverse' > "$APT_SOURCES_DIR/mongodb-org-7.0.list"
  printf 'Types: deb\nURIs: https://repo.mongodb.org/apt/ubuntu\nSuites: jammy/mongodb-org/7.0\nEnabled: no\n' > "$APT_SOURCES_DIR/mongodb.sources"
  deb_install; expect_rc 0 "other apt sources (not MongoDB's), and switched-off MongoDB ones, do not stop it"
}

test_deb_db_note_mongod_refused() {
  make_mongo_dir "$FEDHUB_MONGO_DATA"; touch "$ST/mongo-down"
  deb_install
  check "unknown version, mongod started but not answering: the folder is not marked" test ! -e "$FEDHUB_MONGO_DATA/.c4raven-mongodb-version"
  check "  ... says so" grep -q "is not marked as MongoDB 8.0's" <<< "$OUT"
  rm "$ST/mongo-down"
  deb_install
  check "once it answers: marked" grep -qx 8.0 "$FEDHUB_MONGO_DATA/.c4raven-mongodb-version"
}

test_deb_mongo_key_pinned() {
  touch "$ST/bad-mongo-key"
  deb_install; expect_rc 1 "MongoDB's key with another fingerprint: stops"
  check "  ... says so" grep -q 'is not the one expected' <<< "$OUT"
  check "  ... no key, no repository" bash -c '! ls "$1"/mongodb-server-* "$2"/mongodb-org-* 2>/dev/null' _ "$KEYRING_DIR" "$APT_SOURCES_DIR"
  rm "$ST/bad-mongo-key"; touch "$ST/extra-mongo-key"
  deb_install; expect_rc 1 "MongoDB's key with another key appended: stops"
  check "  ... says what the file holds" grep -q 'holds 4B0752C1BCA238C0B4EE14DC41DE058A4E7DCA05 2222222222222222222222222222222222222222' <<< "$OUT"
  check "  ... no key, no repository" bash -c '! ls "$1"/mongodb-server-* "$2"/mongodb-org-* 2>/dev/null' _ "$KEYRING_DIR" "$APT_SOURCES_DIR"
  rm "$ST/extra-mongo-key"
  deb_install; expect_rc 0 "the right key: installs"
}

test_check_not_installed() {
  run_fh --check; expect_rc 3 "--check on a server without Federation Hub"
  check "says not installed" grep -q "not installed" <<< "$OUT"
}

test_port_timeout() {
  touch "$ST/ports-down"
  export FEDHUB_WAIT_SECS=2
  deb_install; expect_rc 1 "ports never open -> failure"
  check "prints the journal" grep -q 'journalctl -u federation-hub -n 60' "$L/journalctl"
  rm "$ST/ports-down"
  run_fh; expect_rc 0 "re-run after the failure completes it"
}

test_letsencrypt_ui() {
  deb_install; expect_rc 0 "install"
  local u=$FEDHUB_ROOT/configs/federation-hub-ui.yml c=$RAVEN_HOME/data/config.yml
  echo jks > "$FEDHUB_ROOT/certs/files/fh.example.test-letsencrypt.jks"
  sed -i "s#^keystoreFile:.*#keystoreFile: $FEDHUB_ROOT/certs/files/fh.example.test-letsencrypt.jks#; s#^keyAlias:.*#keyAlias: admin-alias#" "$u"
  # The UI certificate is for another name than the broker's; the admin set
  # Raven's API address to it. CA_BUNDLE still points at the hub CA from the
  # first run.
  python3 -c 'import yaml,sys; p=sys.argv[1]; c=yaml.safe_load(open(p)); c["RAVEN_FEDHUB_API_ADDRESS"]="https://fed.example.net:9100/api"; yaml.safe_dump(c, open(p,"w"))' "$c"
  run_fh --check; expect_rc 4 "--check: public UI but CA_BUNDLE = the hub's private CA -> 4"
  run_fh; expect_rc 0 "re-run with an admin's Let's Encrypt UI keystore"
  check "admin's UI keystore kept" grep -q "letsencrypt.jks" "$u"
  check "admin's keyAlias kept" grep -qx 'keyAlias: admin-alias' "$u"
  check "CA_BUNDLE from the earlier run removed (system trust)" test -z "$(yaml_get "$c" RAVEN_FEDHUB_CA_BUNDLE)"
  check "hand-set API address (another name) kept" test "$(yaml_get "$c" RAVEN_FEDHUB_API_ADDRESS)" = "https://fed.example.net:9100/api"
  check "broker address still the hub's host" test "$(yaml_get "$c" RAVEN_FEDHUB_BROKER_ADDRESS)" = "fh.example.test:9102"
  run_fh --check; expect_rc 0 "--check: public UI with its own API host name is connected"
  # An admin's own bundle is not removed.
  echo "RAVEN_FEDHUB_CA_BUNDLE: /etc/ssl/certs/ca-certificates.crt" >> "$c"
  run_fh; expect_rc 0 "re-run with an admin-set CA bundle"
  check "  ... kept" test "$(yaml_get "$c" RAVEN_FEDHUB_CA_BUNDLE)" = /etc/ssl/certs/ca-certificates.crt
}

test_existing_certs_no_passwords() {
  deb_install; expect_rc 0 "install"
  rm "$FEDHUB_ROOT/certs/.fedhub-cert-passwords"
  run_fh; expect_rc 1 "existing CA without its passwords file: stops instead of minting mismatched keys"
}

test_docker_rhel_e2e() {
  set_os rocky 9 "rhel centos fedora"
  local z="$HOME/Downloads/takserver-fed-hub-docker-5.8-RELEASE-75.zip" v=5.8-RELEASE-75 dir
  make_zip "$z" "$v"
  printf 'y\n\n' > "$T/tty"   # use the found zip; default host
  FEDHUB_TTY=$T/tty run_fh
  expect_rc 0 "Docker install on Rocky, found in Downloads, default host"
  dir=$FEDHUB_DOCKER_BASE/$v
  check "podman from the distribution, nothing replaced" bash -c 'grep -q "install -y -q podman" "$1" && ! grep -qE "docker|allowerasing" "$1"' _ "$L/dnf"
  check "unpacked to /opt/fedhub-docker/<ver>" test -f "$dir/tak/version.txt"
  check "network + both images" bash -c 'grep -q "network create fedhub-$1" "$2" && grep -q "build -t localhost/fedhub-db:$1" "$2" && grep -q "build -t localhost/fedhub:$1" "$2"' _ "$v" "$L/docker"
  check "DB container: persistent dir, alias hub-db, 27017 NOT published, restart policy" bash -c 'l=$(grep "run .*--name fedhub-db-" "$1"); grep -q -- "--restart unless-stopped" <<< "$l" && grep -q -- "--network-alias hub-db" <<< "$l" && grep -q "$2:/var/lib/mongodb:z" <<< "$l" && ! grep -q 27017 <<< "$l"' _ "$L/docker" "$FEDHUB_DOCKER_DB_DIR"
  check "hub container publishes 9100-9102" bash -c 'l=$(grep "run .*--name fedhub-5" "$1"); grep -q -- "-p 9100:9100 -p 9101:9101 -p 9102:9102" <<< "$l" && grep -q -- "--restart unless-stopped" <<< "$l"' _ "$L/docker"
  local b=$dir/tak/federation-hub/configs/federation-hub-broker.yml
  check "db password set before the DB's first start" bash -c 'grep -qE "^dbPassword: \"[0-9a-f]{32}\"$" "$1"' _ "$b"
  check "dbHost hub-db" grep -qx 'dbHost: "hub-db"' "$b"
  check "docker: broker config 0600" test "$(stat -c %a "$b")" = 600
  check "docker: CA group in the active policy" grep -q '"FederationGroup"' "$dir/tak/federation-hub/ui_generated_policy.json"
  check "docker: admin .p12 + password file for Raven" test -s "$RAVEN_HOME/data/fedhub/fedhub-admin.p12" -a -s "$RAVEN_HOME/data/fedhub/fedhub-admin.p12.password"
  check "container paths in the broker config" grep -qx 'keystoreFile: "/opt/tak/federation-hub/certs/files/192.0.2.10.jks"' "$b"
  check "server cert for the default IP (host-side files)" test -s "$dir/tak/federation-hub/certs/files/192.0.2.10.jks"
  check "admin authorised inside the container" grep -q "exec fedhub-$v java -jar /opt/tak/federation-hub/jars/federation-hub-manager.jar" "$L/docker"
  check "container restarted after certs" test -s "$L/docker-restarts"
  check "Raven pointed at the IP" test "$(yaml_get "$RAVEN_HOME/data/config.yml" RAVEN_FEDHUB_BROKER_ADDRESS)" = "192.0.2.10:9102"
  check "copied from the host-side cert dir" cmp -s "$dir/tak/federation-hub/certs/files/ca.pem" "$RAVEN_HOME/data/fedhub/ca.pem"
  local pw; pw=$(grep '^dbPassword' "$b")
  : > "$L/docker"; : > "$L/docker-restarts"
  run_fh; expect_rc 0 "Docker re-run"
  check "re-run: nothing fixed" bash -c '! grep -q "fixed:" <<< "$1"' _ "$OUT"
  check "re-run: no build/run/restart" bash -c '! grep -qE "docker (build|run|network create)" "$1" && [ ! -s "$2" ]' _ "$L/docker" "$L/docker-restarts"
  check "re-run: db password unchanged" test "$(grep '^dbPassword' "$b")" = "$pw"
  run_fh --check; expect_rc 0 "--check docker"
}

test_legacy_check_only() {
  # The live box: .deb installed by hand, app user = the tak user, config.yml
  # only overrides the API address; the rest are code defaults that point
  # straight at /opt/tak/... (here FEDHUB_ROOT).
  make_fh_tree "$FEDHUB_ROOT"
  mkdir -p "$FEDHUB_ROOT/certs/files"
  for x in fedhub-admin.pem fedhub-admin-unencrypted.key raven-federate.pem raven-federate-unencrypted.key; do echo x > "$FEDHUB_ROOT/certs/files/$x"; done
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/ca.key" -days 30 -out "$FEDHUB_ROOT/certs/files/ca.pem" -subj "/C=US/O=ZZ/CN=C4Raven-FedHub-CA" 2>/dev/null
  # As live: the UI serves a Let's Encrypt keystore, and the CA group was added by hand.
  echo jks > "$FEDHUB_ROOT/certs/files/tak.example.net-letsencrypt.jks"
  sed -i "s#^keystoreFile:.*#keystoreFile: $FEDHUB_ROOT/certs/files/tak.example.net-letsencrypt.jks#" "$FEDHUB_ROOT/configs/federation-hub-ui.yml"
  local uid; uid=$(load_libs; fh_set_context deb; fh_ca_group_uid)
  python3 -I -c 'import json,sys; json.dump({"name":"Tak","version":"v3","policy":{"entities":[{"id":"1","type":"FederationGroup","name":sys.argv[2],"config":{"enabled":True}}],"rules":[],"groupSets":[]}}, open(sys.argv[1],"w"))' "$FEDHUB_ROOT/ui_generated_policy.json" "$uid"
  printf 'users:\n- username: "fedhub-admin"\n' > "$FEDHUB_ROOT/authorized_users.yml"
  echo 5.8-RELEASE75 > "$ST/pkg-version"
  touch "$SYSTEMD_DIR/federation-hub.service" "$SYSTEMD_DIR/fedhub_bridge.service"
  local legacy=$T/legacy
  mkdir -p "$legacy"; printf 'RAVEN_FEDHUB_API_ADDRESS: https://fed.example.net:9100/api\nSECRET_KEY: x\n' > "$legacy/config.yml"
  rm -f "$RAVEN_HOME/.install-answers"
  local before; before=$(md5sum "$legacy/config.yml" "$FEDHUB_ROOT"/configs/* "$FEDHUB_ROOT/ui_generated_policy.json")
  RAVEN_DATA_DIR=$legacy RAVEN_VENV=$RAVEN_HOME/c4raven-server/.venv RAVEN_SECRETS_FILE="" run_fh --check
  expect_rc 0 "legacy layout: --check reports installed and connected"
  check "legacy: nothing changed" test "$before" = "$(md5sum "$legacy/config.yml" "$FEDHUB_ROOT"/configs/* "$FEDHUB_ROOT/ui_generated_policy.json")"
  check "legacy: --check created no lock file" test ! -e "$T/c4raven-updater.lock"
  chmod 000 "$FEDHUB_ROOT/certs/files/raven-federate-unencrypted.key"
  if [ "$(id -u)" != 0 ]; then
    RAVEN_DATA_DIR=$legacy RAVEN_VENV=$RAVEN_HOME/c4raven-server/.venv RAVEN_SECRETS_FILE="" run_fh --check
    expect_rc 4 "legacy: unreadable key -> 4"
  fi
  # fedhub_section never repairs the legacy layout.
  local stub=$T/stub-fedhub.sh out
  printf '#!/bin/bash\necho "stub $*" >> "%s/stub-calls"\n[ "$1" = --check ] && exit 4\nexit 0\n' "$L" > "$stub"
  out=$(load_libs; FEDHUB_SCRIPT=$stub; fedhub_section legacy 2>&1; echo "rc=$?")
  check "legacy section returns 0" grep -q 'rc=0' <<< "$out"
  check "legacy section only ran --check" test "$(cat "$L/stub-calls")" = "stub --check"
  check "legacy section prints guidance" grep -q "nothing was changed" <<< "$out"
}

test_section() {
  local stub=$T/stub-fedhub.sh out
  # not installed, terminal, install fails -> warning, still 0
  printf '#!/bin/bash\necho "stub $*" >> "%s/stub-calls"\n[ "$1" = --check ] && { echo "Federation Hub: not installed"; exit 3; }\nexit 1\n' "$L" > "$stub"
  touch "$T/tty"
  out=$(load_libs; FEDHUB_SCRIPT=$stub FEDHUB_TTY=$T/tty; set -e; fedhub_section raven 2>&1; echo "rc=$?")
  check "a failing install does not fail the section (set -e caller)" grep -q 'rc=0' <<< "$out"
  check "  ... ran the installer interactively" grep -qx 'stub ' "$L/stub-calls"
  check "  ... warns with the retry command" grep -q "Retry with: $stub --artifact" <<< "$out"
  : > "$L/stub-calls"
  out=$(load_libs; FEDHUB_SCRIPT=$stub FEDHUB_TTY=$T/no-tty; fedhub_section raven 2>&1; echo "rc=$?")
  check "no terminal: only warns with the command" bash -c 'grep -q "rc=0" <<< "$1" && [ "$(cat "$2")" = "stub --check" ] && grep -q -- "--artifact" <<< "$1"' _ "$out" "$L/stub-calls"
  : > "$L/stub-calls"
  printf 'RAVEN_FEDHUB_DECLINED=1\n' >> "$RAVEN_HOME/.install-answers"
  out=$(load_libs; FEDHUB_SCRIPT=$stub FEDHUB_TTY=$T/tty; fedhub_section raven 2>&1)
  check "declined: not offered again" test "$(cat "$L/stub-calls")" = "stub --check"
  # installed, not connected -> --yes
  : > "$L/stub-calls"
  printf '#!/bin/bash\necho "stub $*" >> "%s/stub-calls"\n[ "$1" = --check ] && exit 4\nexit 0\n' "$L" > "$stub"
  out=$(load_libs; FEDHUB_SCRIPT=$stub; fedhub_section raven 2>&1; echo "rc=$?")
  check "4 on the raven layout runs --yes" grep -qx 'stub --yes' "$L/stub-calls"
  : > "$L/stub-calls"
  out=$(load_libs; FEDHUB_SCRIPT=$stub; RAVEN_FEDHUB_SKIP=1; fedhub_section raven 2>&1)
  check "RAVEN_FEDHUB_SKIP=1: not even checked" test ! -s "$L/stub-calls"
  # The real script's --check exit 3 through the section, no terminal.
  out=$(load_libs; FEDHUB_TTY=$T/no-tty; HERE=$REPO; fedhub_section raven 2>&1; echo "rc=$?")
  check "real --check through the section: warns, returns 0" bash -c 'grep -q "rc=0" <<< "$1" && grep -q "not installed" <<< "$1"' _ "$out"
  sed -i '/^RAVEN_FEDHUB_DECLINED=/d' "$RAVEN_HOME/.install-answers"
  out=$(load_libs; FEDHUB_TTY=$T/no-tty; HERE=$REPO; fedhub_section raven 2>&1)
  check "  ... names the .deb on Ubuntu" grep -q "Download it from tak.gov (the .deb, or the Docker .zip)" <<< "$out"
  set_os rocky 9 "rhel centos fedora"
  out=$(load_libs; FEDHUB_TTY=$T/no-tty; HERE=$REPO; fedhub_section raven 2>&1)
  check "  ... and the .rpm on Rocky" grep -q "Download it from tak.gov (the .rpm, or the Docker .zip)" <<< "$out"
  out=$(load_libs; FEDHUB_TTY=$T/no-tty; HERE=$REPO; fedhub_section legacy 2>&1)
  check "  ... legacy layout on Rocky: the .rpm's file name" grep -q -- "--artifact /path/to/takserver-fed-hub-<ver>.noarch.rpm" <<< "$out"
}

test_finish_install_wiring() {
  check "finish-install.sh calls fedhub_section before its summary" bash -c 'awk "/fedhub_section raven/{a=NR} /finish-install.sh done/{b=NR} END{exit !(a && b && a < b)}" "$1"' _ "$REPO/finish-install.sh"
  check "update.sh calls fedhub_section with the layout" grep -q 'fedhub_section "$LAYOUT"' "$REPO/update.sh"
  check "update.sh offline branch too" grep -q 'fedhub_section offline' "$REPO/update.sh"
}

test_mongo_kernel() {
  load_libs
  local v
  for v in 6.19.0 6.19.3-arch1 7.0.0-15-generic 7.0.0 7.0.13; do
    check "kernel $v trips MongoDB 8's check" fh_kver_affected "$v"
  done
  for v in 6.18.9 6.8.0-50-generic 7.0.14 7.1.0 5.15.0-100-generic garbage ""; do
    check "kernel '$v' does not" bash -c '! fh_kver_affected "$1"' _ "$v"
  done 2>/dev/null
  # Ubuntu: uname -r says 7.0.0-N whatever upstream it carries.
  FH_KERNEL_RELEASE=7.0.0-43-generic; printf 'Ubuntu 7.0.0-43.43-generic 7.0.14\n' > "$FH_VERSION_SIGNATURE"
  check "Ubuntu 7.0.0-N counts as affected even when version_signature says 7.0.14" fh_mongo_kernel_affected
  FH_KERNEL_RELEASE=6.8.0-50-generic; printf 'Ubuntu 6.8.0-50.51-generic 6.8.12\n' > "$FH_VERSION_SIGNATURE"
  check "24.04's 6.8 kernel is not affected" bash -c '! fh_mongo_kernel_affected'
}

test_deb_kernel_dropin() {
  export FH_KERNEL_RELEASE=7.0.0-15-generic
  deb_install; expect_rc 0 "deb install on a 7.0.0 kernel"
  local d=$SYSTEMD_DIR/mongod.service.d/raven-kernel-rseq.conf
  check "mongod drop-in written" grep -qx 'Environment=GLIBC_TUNABLES=glibc.pthread.rseq=1' "$d"
  check "  ... and said so" grep -q 'glibc.pthread.rseq=1' <<< "$OUT"
  run_fh --host fh.example.test; expect_rc 0 "re-run"
  check "re-run leaves the drop-in alone" grep -q 'mongod drop-in for this kernel present' <<< "$OUT"
}

test_deb_no_dropin_old_kernel() {
  deb_install; expect_rc 0 "deb install on a 6.8 kernel"
  check "no mongod drop-in on an unaffected kernel" test ! -e "$SYSTEMD_DIR/mongod.service.d/raven-kernel-rseq.conf"
}

test_no_avx() {
  printf 'flags\t\t: fpu sse2 sse4_2\n' > "$FH_CPUINFO"
  deb_install; expect_rc 0 "no AVX: installs with MongoDB 4.4 in a container"
  check "  ... saying why" grep -q 'no AVX' <<< "$OUT"
  check "  ... not MongoDB 8" bash -c '! grep -q mongodb-org "$1/apt" 2>/dev/null' _ "$L"
  check "  ... podman installed for it" grep -q 'install -y -q podman' "$L/apt"
  check "  ... mongo:4.4 started" grep -q "library/mongo@sha256:4be76f674fc4b27859816811b8baa3c51830eb1dbf4ca81a51e26b79edd662ef mongod --auth" "$L/docker"
}

t skip                test_skip
t discovery           test_discovery
t discovery_rpm       test_discovery_rpm
t discovery_sudo_home test_discovery_sudo_home
t prompt              test_prompt
t mode                test_mode
t mongo_repo          test_mongo_repo
t mongo_kernel        test_mongo_kernel
t deb_kernel_dropin   test_deb_kernel_dropin
t deb_old_kernel      test_deb_no_dropin_old_kernel
t no_avx              test_no_avx
t deb_e2e             test_deb_e2e
t check_not_installed test_check_not_installed
t port_timeout        test_port_timeout
t letsencrypt_ui      test_letsencrypt_ui
t unencrypted_key     test_unencrypted_key_refresh
t federate_cert_eku  test_federate_cert_server_use
t server_cert_san    test_server_cert_san
t host_change         test_host_change
t resolve_host        test_resolve_host
t firewall_failure    test_firewall_failure
t db_dir_version      test_db_dir_version
t deb_mongo_key       test_deb_mongo_key_pinned
t deb_db_same         test_deb_old_database_same_version
t deb_db_older        test_deb_old_database_older_version
t deb_db_unpublished  test_deb_old_database_unpublished
t deb_db_major_below  test_deb_old_database_one_major_below
t deb_db_unpinned_key test_deb_old_database_unpinned_key
t deb_db_unknown      test_deb_old_database_unknown
t deb_db_stale_source test_deb_old_database_stale_source
t deb_db_other_source test_deb_old_database_unrelated_source
t deb_db_note_refused test_deb_db_note_mongod_refused
t firewall_record     test_firewall_record
t firewall_resumed    test_firewall_new_hub_resumed
t existing_certs      test_existing_certs_no_passwords
t docker_rhel_e2e     test_docker_rhel_e2e
t legacy              test_legacy_check_only
t section             test_section
t finish_install      test_finish_install_wiring
t bridge_restart      test_bridge_restart_units

echo
pass=$(grep -c '^PASS' "$RESULTS"); fail=$(grep -c '^FAIL' "$RESULTS")
echo "$pass passed, $fail failed"
grep '^FAIL' "$RESULTS" | sed 's/^FAIL /  - /'
rm -f "$RESULTS"
[ "$fail" = 0 ]
