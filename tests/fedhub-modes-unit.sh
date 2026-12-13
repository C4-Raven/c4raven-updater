#!/usr/bin/env bash
# Single-quoted bash -c snippets take their arguments positionally on purpose.
# shellcheck disable=SC2016,SC2015
# Tests for the two install modes of install-fedhub.sh (lib/fedhub_deb.sh and
# lib/fedhub_docker.sh): upgrades and re-installs of the Docker release, the
# database password, the certificates without a running hub, snap Docker,
# --check needing running containers; and for the .deb: the Java dependency
# on Debian 13, MongoDB on arm64, the database login check, the unit written
# despite a SysV-generated one, mongod enabled, and a dead hub restarted; and
# for the .rpm on Rocky: MongoDB's yum repository and pinned key, Java, dnf,
# upgrades and downgrades, the package's own unit, SELinux, no AVX.
#
# Same approach as tests/fedhub-unit.sh: every system command is a stub on
# PATH and every path points into a temporary directory; no root, Docker,
# MongoDB or network needed.
#
#   bash tests/fedhub-modes-unit.sh            # all tests
#   bash tests/fedhub-modes-unit.sh docker     # tests whose name matches
#
# Safe on a live server: it refuses to run unless `sudo` resolves to its own
# stub, and nothing it runs touches /opt, /etc or /var.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ME=$(id -un)
FILTER="${1:-}"
RESULTS=$(mktemp "${TMPDIR:-/tmp}/fedhub-modes-results.XXXXXX")
V1=5.7-RELEASE-20
V2=5.8-RELEASE-75

# ---- fixture -----------------------------------------------------------------------
new_env() {
  T=$(mktemp -d "${TMPDIR:-/tmp}/fedhub-modes.XXXXXX")
  S=$T/shims; ST=$T/state; L=$T/log
  mkdir -p "$S" "$ST/active" "$ST/enabled" "$ST/docker/images" "$ST/docker/networks" "$ST/docker/containers" \
           "$L" "$T/home/Downloads" "$T/systemd" "$T/systemd-lib" "$T/optbin" "$T/etc"
  export PATH="$S:$PATH" TMPDIR=$T HOME=$T/home
  unset SUDO_USER RAVEN_UPDATER_LOCKED RAVEN_FEDHUB_ARTIFACT RAVEN_FEDHUB_DEB RAVEN_DOMAIN RAVEN_FEDHUB_SKIP RAVEN_VENV FEDHUB_DOCKER_DB_CREDS
  export ST L T S
  export FEDHUB_ROOT=$T/opt/tak/federation-hub FEDHUB_TAK_USER=$ME FEDHUB_ROOT_OWNER=$ME
  export FEDHUB_DOCKER_BASE=$T/opt/fedhub-docker FEDHUB_DOCKER_DB_DIR=$T/var/lib/fedhub-docker-mongodb
  export SYSTEMD_DIR=$T/systemd SYSTEMD_LIB_DIRS=$T/systemd-lib MONGOD_CONF=$T/etc/mongod.conf
  export APT_SOURCES_DIR=$T/etc/apt KEYRING_DIR=$T/keyrings YUM_REPOS_DIR=$T/etc/yum.repos.d RPM_GPG_DIR=$T/rpm-gpg
  export FEDHUB_MONGOD_BIN=fake-mongod FEDHUB_MONGOSH_BIN=fake-mongosh FEDHUB_WAIT_SECS=4 FEDHUB_MONGO_WAIT_SECS=2 FEDHUB_MONGO_SETTLE_SECS=0
  export FEDHUB_TTY=$T/no-tty FEDHUB_ARCH=amd64
  unset RAVEN_FEDHUB_NEW_DATABASE RAVEN_FEDHUB_ENGINE RAVEN_FEDHUB_IMAGES RAVEN_OFFLINE_INSTALL
  export FEDHUB_MONGO44_BASE=$T/var/lib/fedhub-mongodb44 FEDHUB_MONGO_DATA=$T/var/lib/mongodb
  mkdir -p "$ST/podman/images" "$ST/podman/networks" "$ST/podman/containers" "$T/podman-helpers"
  touch "$T/podman-helpers/aardvark-dns"; chmod +x "$T/podman-helpers/aardvark-dns"
  export FH_PODMAN_HELPERS=$T/podman-helpers
  set_cpu avx
  export RAVEN_USER=$ME RAVEN_HOME=$T/raven RAVEN_ASSUME_SYSTEMD=1 NO_COLOR=1 RETRY_ATTEMPTS=1
  export OS_RELEASE=$T/os-release RAVEN_FIREWALL_RECORD=$T/fw-record FEDHUB_MONGOD_LOG=$T/var/log/mongod.log
  unset RAVEN_FIREWALL_REOPEN
  write_shims
  set_os ubuntu noble
  [ "$(command -v sudo)" = "$S/sudo" ] || { echo "sudo is not the stub; refusing to run"; exit 1; }
  make_raven
  cd "$T" || exit 1
}
set_os() {  # set_os ID CODENAME [ID_LIKE [VERSION_ID]]
  printf 'ID=%s\nVERSION_CODENAME=%s\nID_LIKE="%s"\n' "$1" "$2" "${3:-}" > "$OS_RELEASE"
  [ -z "${4:-}" ] || printf 'VERSION_ID="%s"\n' "$4" >> "$OS_RELEASE"
}
set_rocky() { set_os rocky "" "rhel centos fedora" "${1:-9.5}"; }

set_cpu() {  # set_cpu avx|no-avx
  export FH_CPUINFO=$T/cpuinfo FH_KERNEL_RELEASE=6.8.0-50-generic FH_VERSION_SIGNATURE=$T/no-version-signature
  if [ "$1" = avx ]; then printf 'flags\t\t: fpu sse2 avx avx2\n'; else printf 'flags\t\t: fpu sse2 sse4_2\n'; fi > "$FH_CPUINFO"
}
# Only podman, or both engines (the podman stub is the docker one; it goes by its name).
use_podman() { mv "$S/docker" "$S/podman"; }
add_podman() { cp "$S/docker" "$S/podman"; }

make_raven() {
  local r=$RAVEN_HOME
  mkdir -p "$r/data/logs" "$r/c4raven-server/.venv/bin"
  ln -s "$(command -v python3)" "$r/c4raven-server/.venv/bin/python"
  printf '#!/bin/sh\nexit 0\n' > "$r/c4raven-server/.venv/bin/fedhub_bridge"; chmod +x "$r/c4raven-server/.venv/bin/fedhub_bridge"
  printf 'RAVEN_FEDHUB_ENABLE: true\nSECRET_KEY: s3cret\n' > "$r/data/config.yml"
  printf 'RAVEN_DATA_FOLDER=%s\nRAVEN_FEDHUB_ENABLE=False\n' "$r/data" > "$r/.raven-secrets.env"
  chmod 600 "$r/.raven-secrets.env"
  printf 'RAVEN_DOMAIN=\n' > "$r/.install-answers"
  touch "$T/systemd/raven.service"
}

# The tree a Federation Hub release unpacks to (federation-hub/ under DIR).
# configure.sh behaves like the package's: it adds a dbPassword only when the
# config has none, and createUser fails when the user already exists.
make_fh_tree() {
  local fh=$1 docker=${2:-0}
  mkdir -p "$fh/certs" "$fh/configs" "$fh/scripts/db" "$fh/jars" "$fh/policies"
  touch "$fh/jars/federation-hub-broker.jar" "$fh/jars/federation-hub-manager.jar"
  cat > "$fh/certs/makeRootCa.sh" <<'EOF'
#!/bin/bash
[ -n "$CAPASS" ] && [ -n "$STATE" ] || { echo "metadata not set" >&2; exit 1; }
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
    echo 'keystoreFile: /opt/tak/federation-hub/certs/files/takserver.jks'
    echo 'keystorePassword: atakatak'
    echo 'truststoreFile: /opt/tak/federation-hub/certs/files/fed-truststore.jks'
    echo 'truststorePassword: atakatak'
    echo 'caFile: /opt/tak/federation-hub/certs/files/ca.pem'
    echo 'v1Enabled: false'
    echo 'v2Enabled: true'
    if [ "$docker" = 1 ]; then echo 'dbUsername: martiuser'; echo 'dbPassword: '; echo 'dbHost: localhost'; fi
  } > "$fh/configs/federation-hub-broker.yml"
  printf 'keystoreFile: /opt/tak/federation-hub/certs/files/takserver.jks\nkeystorePassword: atakatak\ntruststoreFile: /opt/tak/federation-hub/certs/files/truststore-root.jks\ntruststorePassword: atakatak\nkeyAlias: takserver\n' \
    > "$fh/configs/federation-hub-ui.yml"
  printf '#!/bin/bash\nexport JDK_JAVA_OPTIONS="-DIGNITE_UPDATE_NOTIFIER=false"\n' > "$fh/scripts/federation-hub-ui.sh"
  cat > "$fh/scripts/db/configure.sh" <<'EOF'
#!/bin/bash
y="$FEDHUB_ROOT/configs/federation-hub-broker.yml"
grep -qE '^dbPassword: *[^ ]' "$y" || echo "dbPassword: generatedpw" >> "$y"
pw=$(sed -nE 's/^dbPassword: *"?([^"]*)"?$/\1/p' "$y" | head -n 1)
echo "db.createUser({user: 'martiuser', pwd: '$pw', roles: []})"
[ -e "$ST/mongo-user" ] || printf '%s' "$pw" > "$ST/mongo-user"
printf 'security:\n  authorization: "enabled"\n' > "$MONGOD_CONF"
echo configure >> "$L/calls"
echo "Mongo Setup!"
EOF
  chmod +x "$fh/scripts/db/configure.sh" "$fh/scripts/federation-hub-ui.sh"
}

make_deb() {  # make_deb DIR VERSION -> path
  mkdir -p "$1"
  printf 'fake deb\n' > "$1/takserver-fed-hub_${2}_all.deb"
  printf '%s' "$1/takserver-fed-hub_${2}_all.deb"
}
# A stand-in for TAK.gov's rpm: the rpm lead's magic, then the header fields
# the rpm stub answers (NAME, VERSION, RELEASE).
make_rpm() {  # make_rpm DIR VERSION-RELEASE [NAME] -> path
  local v=${2%%-*} r=${2#*-}
  mkdir -p "$1"
  printf '\xed\xab\xee\xdb\nNAME=%s\nVERSION=%s\nRELEASE=%s\n' "${3:-takserver-fed-hub}" "$v" "$r" > "$1/takserver-fed-hub-$2.noarch.rpm"
  printf '%s' "$1/takserver-fed-hub-$2.noarch.rpm"
}
make_zip() {  # make_zip PATH VERSION  (FH_TEST_MONGO: the MongoDB it brings)
  local src=$T/zipsrc/fedhub-docker-$2
  rm -rf "$T/zipsrc"; mkdir -p "$src/docker" "$src/tak"
  echo "$2" > "$src/tak/version.txt"
  printf 'FROM eclipse-temurin:17-jammy\nRUN apt update && \\\n\tapt-get install -y vim\nENTRYPOINT ["x"]\n' > "$src/docker/Dockerfile.fedhub"
  printf 'FROM mongo:%s\nRUN mkdir -p /var/lib/mongodb\n' "${FH_TEST_MONGO:-6.0}" > "$src/docker/Dockerfile.fedhub-db"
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
  # systemctl: show answers FragmentPath ($ST/fragment, else the /etc unit)
  # and SubState ($ST/substate-exited); restart clears that and, with
  # $ST/heal-on-restart, $ST/ports-down.
  cat > "$S/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$L/systemctl"
if [ "$1" = show ]; then
  case " $* " in
    *" FragmentPath "*) if [ -e "$ST/fragment" ]; then cat "$ST/fragment"; elif [ -e "$SYSTEMD_DIR/federation-hub.service" ]; then echo "$SYSTEMD_DIR/federation-hub.service"; fi ;;
    *" SubState "*) [ -e "$ST/substate-exited" ] && echo exited || echo running ;;
  esac
  exit 0
fi
args=()
for a in "$@"; do case "$a" in --quiet|-q|--no-pager) ;; *) args+=("$a") ;; esac; done
set -- "${args[@]}"
act=$1; shift
now=0; [ "${1:-}" = --now ] && { now=1; shift; }
for u in "$@"; do
  u=${u%.service}
  case "$act" in
    is-active)  [ -e "$ST/active/$u" ] || exit 3 ;;
    is-enabled) [ -e "$ST/enabled/$u" ] || exit 1 ;;
    start|restart)
      [ -e "$ST/fail-$u" ] && exit 1; touch "$ST/active/$u"; rm -f "$ST/$u-down"
      [ "$act" = restart ] && echo "$u" >> "$L/restarts"
      [ "$u" = federation-hub ] && { rm -f "$ST/substate-exited"; [ -e "$ST/heal-on-restart" ] && rm -f "$ST/ports-down"; } ;;
    stop) rm -f "$ST/active/$u" ;;
    enable) [ "$now" = 1 ] && [ -e "$ST/fail-$u" ] && exit 1
            touch "$ST/enabled/$u"; [ "$now" = 1 ] && { touch "$ST/active/$u"; rm -f "$ST/$u-down"; } ;;
    cat) [ -e "$SYSTEMD_DIR/$u.service" ] || [ -e "$ST/fragment" ] || exit 1 ;;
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
case "$3" in
  Package) echo takserver-fed-hub ;;
  Version) v=${b#takserver-fed-hub_}; echo "${v%_all.deb}" ;;
  Depends) cat "$ST/deb-depends" 2>/dev/null ;;
esac
EOF
  # apt-cache policy PKG: no candidate when $ST/apt-none-PKG exists.
  cat > "$S/apt-cache" <<'EOF'
#!/bin/bash
echo "apt-cache $*" >> "$L/apt"
p=$2
echo "$p:"; echo "  Installed: (none)"
if [ -e "$ST/apt-none-$p" ]; then echo "  Candidate: (none)"; else echo "  Candidate: 17.0.9+9-1"; fi
EOF
  cat > "$S/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >> "$L/apt"
for a in "$@"; do
  case "$a" in
    /*.deb) . "$T/fixture.sh"; make_fh_tree "$FEDHUB_ROOT"; b=${a##*/}; v=${b#takserver-fed-hub_}; echo "${v%_all.deb}" > "$ST/pkg-version" ;;
    mongodb-org) [ -e "$ST/mongo-install-fails" ] && exit 100
                 printf '#!/bin/sh\nexit 0\n' > "$S/fake-mongod"; chmod +x "$S/fake-mongod" ;;
    mongodb-mongosh) [ -e "$ST/no-mongosh-pkg" ] && exit 100; cp "$T/mongosh-stub" "$S/fake-mongosh" ;;
  esac
done
exit 0
EOF
  # mongosh: logs in when FH_DB_PASS is the password configure.sh created
  # the user with ($ST/mongo-user); exit 1 = no mongod ($ST/mongo-down).
  cat > "$T/mongosh-stub" <<'EOF'
#!/bin/bash
echo "mongosh $*" >> "$L/mongosh"
[ -e "$ST/mongo-down" ] && exit 1
case "$*" in *"ping: 1"*) exit 0 ;; esac
[ -e "$ST/mongo-user" ] && [ "$(cat "$ST/mongo-user")" = "$FH_DB_PASS" ] && [ "$FH_DB_USER" = martiuser ] && exit 0
exit 2
EOF
  cp "$T/mongosh-stub" "$S/fake-mongosh"
  cat > "$S/snap" <<'EOF'
#!/bin/bash
[ "$1 $2" = "list docker" ] && [ -e "$ST/snap-docker" ] && { echo "docker 27.2.0 snap"; exit 0; }
exit 1
EOF
  cat > "$S/java" <<'EOF'
#!/bin/bash
if [ "$1" = -version ]; then
  [ -e "$ST/no-java" ] && { echo 'openjdk version "11.0.2" 2019-01-15' >&2; exit 0; }
  echo 'openjdk version "17.0.9" 2023-10-17' >&2; exit 0
fi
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
  cat > "$S/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$L/calls"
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
  # rpm: -qp reads the stand-in made by make_rpm; -q answers $ST/rpm-version.
  cat > "$S/rpm" <<'EOF'
#!/bin/bash
echo "rpm $*" >> "$L/rpm"
case "$1" in
  -qp) f=${!#}
       [ "$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')" = edabeedb ] || { echo "error: $f: not an rpm package" >&2; exit 1; }
       echo "warning: $f: Header V4 RSA/SHA256 Signature, key ID deadbeef: NOKEY" >&2
       tag=${3#%\{}; tag=${tag%\}}
       sed -n "s/^$tag=//p" "$f" | tr -d '\n'; exit 0 ;;
  -q)  [ -s "$ST/rpm-version" ] && { tr -d '\n' < "$ST/rpm-version"; exit 0; }
       echo "package ${!#} is not installed"; exit 1 ;;
esac
exit 0
EOF
  # dnf: a local rpm unpacks the tree (first install) and, like the package's
  # %post on RHEL, writes the unsupervised federation-hub.service every time;
  # $ST/dnf-noop: it changes nothing (as with an older file). mongodb-org
  # brings the newest MongoDB among the repo files (or $ST/mongod-version).
  cat > "$S/dnf" <<'EOF'
#!/bin/bash
echo "dnf $*" >> "$L/dnf"
for a in "$@"; do
  case "$a" in
    /*.rpm)
      [ -e "$ST/dnf-noop" ] && continue
      . "$T/fixture.sh"
      if [ -d "$FEDHUB_ROOT/configs" ]; then
        printf '#!/bin/bash\nexport JDK_JAVA_OPTIONS="-DIGNITE_UPDATE_NOTIFIER=false"\n' > "$FEDHUB_ROOT/scripts/federation-hub-ui.sh"
      else
        make_fh_tree "$FEDHUB_ROOT"
      fi
      printf '%s-%s' "$(sed -n 's/^VERSION=//p' "$a")" "$(sed -n 's/^RELEASE=//p' "$a")" > "$ST/rpm-version"
      printf '[Unit]\nDescription=Federation Hub Service\nAfter=network.target\n\n[Service]\nType=simple\nWorkingDirectory=/opt/tak/federation-hub/scripts\n\nExecStart=/bin/bash -c "./federation-hub-policy.sh & ./federation-hub-plugin-manager.sh & ./federation-hub-ui.sh & ./federation-hub-broker.sh"\nRemainAfterExit=yes\nUser=tak\nGroup=tak\nStandardOutput=null\nStandardError=null\n\n[Install]\nWantedBy=multi-user.target\n' > "$SYSTEMD_DIR/federation-hub.service"
      rm -f "$ST/active/federation-hub" ;;   # the package's preinst stops the hub
    mongodb-org)
      [ -e "$ST/mongo-install-fails" ] && exit 1
      v=$(cat "$ST/mongod-version" 2>/dev/null || ls "$YUM_REPOS_DIR" 2>/dev/null | sed -n 's/^mongodb-org-\(.*\)\.repo$/\1/p' | sort -V | tail -n 1)
      printf '#!/bin/sh\n[ "$1" = --version ] && echo "db version v%s.4"\nexit 0\n' "$v" > "$S/fake-mongod"; chmod +x "$S/fake-mongod" ;;
    mongodb-mongosh) cp "$T/mongosh-stub" "$S/fake-mongosh" ;;
    java-17-openjdk-headless) rm -f "$ST/no-java" ;;
  esac
done
exit 0
EOF
  # SELinux: off unless $ST/selinux; the policy labels nothing mongod_var_lib_t
  # until semanage adds a rule ($ST/fc-rule).
  printf '#!/bin/bash\n[ -e "$ST/selinux" ]\n' > "$S/selinuxenabled"
  printf '#!/bin/bash\n[ -e "$ST/fc-rule" ] && echo system_u:object_r:mongod_var_lib_t:s0 || echo system_u:object_r:var_lib_t:s0\n' > "$S/matchpathcon"
  printf '#!/bin/bash\necho "semanage $*" >> "$L/selinux"\n[ -e "$ST/no-semanage" ] && exit 1\ntouch "$ST/fc-rule"\n' > "$S/semanage"
  printf '#!/bin/bash\necho "restorecon $*" >> "$L/selinux"\n' > "$S/restorecon"
  printf '#!/bin/bash\n[ "$1" = status ] && echo "Status: inactive"\nexit 0\n' > "$S/ufw"
  printf '#!/bin/bash\nexit 252\n' > "$S/firewall-cmd"
  # docker: state in $ST/docker; a container file holds true/false (running).
  # exec maps /opt/tak onto the release's tak/. With $ST/hub-exits the hub
  # container stops at once unless its CA exists.
  cat > "$S/docker" <<'EOF'
#!/bin/bash
E=${0##*/}; D=$ST/$E
echo "$E $*" >> "$L/$E"
# A stopped daemon answers nothing but --version, and lists no containers.
[ "$1" != --version ] && [ -e "$ST/$E-down" ] && { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
ver() { local n=${1#c4raven-}; n=${n#fedhub-certs-}; n=${n#fedhub-db-}; printf '%s' "${n#fedhub-}"; }
map() { printf '%s' "$FEDHUB_DOCKER_BASE/$(ver "$1")/tak"; }
state() {  # state NAME -> true|false
  case "$1" in
    fedhub-[0-9]*) if [ -e "$ST/hub-exits" ] && [ ! -s "$(map "$1")/federation-hub/certs/files/ca.pem" ]; then echo false; return; fi ;;
  esac
  echo true
}
case "$1" in
  --version) [ "$E" = podman ] && echo "podman version $(cat "$ST/podman-version" 2>/dev/null || echo 5.4.0)" || echo "Docker version 26.1.0" ;;
  info) [ ! -e "$ST/$E-down" ] ;;
  pull) touch "$D/images/${2//\//_}" ;;
  load) f=${3##*/}; touch "$D/images/$(sed 's/_\([^_]*\)\.tar$/:\1/' <<< "$f")" ;;
  rename) mv "$D/containers/$2" "$D/containers/$3" ;;
  stop) echo false > "$D/containers/$2" ;;
  ps) for f in "$D"/containers/*; do [ -e "$f" ] && basename "$f"; done; exit 0 ;;
  network) case "$2" in inspect) [ -e "$D/networks/$3" ] ;; create) touch "$D/networks/$3" ;; esac ;;
  image) [ -e "$D/images/${3//\//_}" ] ;;
  container) n=${!#}; [ -e "$D/containers/$n" ] || exit 1
    case "$4" in *Labels*) grep -q -- "c4raven.mongo=4.4 .*--name $n " "$L/$E" && echo 4.4; exit 0 ;; esac
    [ "$3" = -f ] && cat "$D/containers/$n"; exit 0 ;;
  build) shift; while [ "$#" -gt 0 ]; do [ "$1" = -t ] && touch "$D/images/${2//\//_}"; shift; done ;;
  run) [ -e /proc/$$/fd/9 ] && echo "$*" >> "$L/lock-leak"
       n=""; shift; while [ "$#" -gt 0 ]; do [ "$1" = --name ] && n=$2; shift; done
       case " $* $(tail -n 1 "$L/$E")" in *c4raven.mongo=4.4*) mkdir -p "$FEDHUB_MONGO44_BASE/db"; touch "$FEDHUB_MONGO44_BASE/db/WiredTiger" ;; esac
       state "$n" > "$D/containers/$n"; echo id ;;
  start) state "$2" > "$D/containers/$2" ;;
  rm) shift; for a in "$@"; do [ "$a" = -f ] && continue; [ -e "$D/containers/$a" ] && echo "$a" >> "$L/docker-rm"; rm -f "$D/containers/$a"; done ;;
  restart) echo restarted >> "$L/docker-restarts" ;;
  logs) echo "(container log)" ;;
  exec)
    if [ "$2" = -i ]; then   # exec -i NAME mongo ...: MongoDB 4.4's shell, the script on stdin
      [ "$(cat "$D/containers/$3" 2>/dev/null)" = true ] && [ "$4" = mongo ] || exit 1
      pw=$(sed -nE 's/^var u = "martiuser", p = "([^"]*)".*/\1/p')
      [ -e "$ST/mongo44-user" ] || printf '%s' "$pw" > "$ST/mongo44-user"
      [ "$(cat "$ST/mongo44-user")" = "$pw" ] || exit 2
      exit 0
    fi
    [ "$3" = getent ] && { [ ! -e "$ST/no-dns" ]; exit; }
    n=$2; shift 2; [ "$(cat "$D/containers/$n" 2>/dev/null)" = true ] || exit 1
    m=$(map "$n")
    if [ "$1" = java ]; then FH_AUTH_HOME=$m/federation-hub java "$2" "$3" "${4//\/opt\/tak/$m}"; exit; fi
    if [ "$1" = bash ] && [ "$2" = -c ]; then
      case "$3" in *dev/tcp*) [ -e "$ST/ports-down" ] && exit 1; exit 0 ;; esac
      exec bash -c "${3//\/opt\/tak/$m}"
    fi ;;
esac
EOF
  chmod +x "$S"/* "$T/mongosh-stub"
  declare -f make_fh_tree > "$T/fixture.sh"
}

# ---- harness ---------------------------------------------------------------------------
ok_()   { echo "PASS" >> "$RESULTS"; printf '  ok   %s\n' "$1"; }
fail_() { echo "FAIL $CUR: $1" >> "$RESULTS"; printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       | /' | tail -n 30; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }
run_fh() { OUT=$(bash "$REPO/install-fedhub.sh" "$@" 2>&1); RC=$?; }
expect_rc() { if [ "$RC" = "$1" ]; then ok_ "$2 (exit $RC)"; else fail_ "$2: expected exit $1, got $RC" "$OUT"; fi; }
has()   { grep -qF -- "$1" <<< "$OUT"; }
lacks() { ! grep -qF -- "$1" <<< "$OUT"; }
yget()  { sed -nE "s/^$2: *\"?([^\"]*)\"?\$/\\1/p" "$1" | head -n 1; }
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

docker_install() {  # docker_install VERSION [args]
  local v=$1; shift
  make_zip "$T/rel/fedhub-docker-$v.zip" "$v"
  run_fh --artifact "$T/rel/fedhub-docker-$v.zip" --host fh.example.test "$@"
}
fhd() { printf '%s' "$FEDHUB_DOCKER_BASE/$1/tak/federation-hub"; }

# ---- Docker ------------------------------------------------------------------------------
test_docker_other_version_refused() {
  docker_install "$V1"; expect_rc 0 "install $V1"
  : > "$L/docker"
  docker_install "$V2"; expect_rc 1 "a second release while $V1's containers exist is refused"
  check "  ... names the containers to remove" has "docker rm -f fedhub-$V1 fedhub-db-$V1"
  check "  ... says the database folder is kept" has "$FEDHUB_DOCKER_DB_DIR"
  check "  ... before anything was created (no $V2 folder)" test ! -e "$FEDHUB_DOCKER_BASE/$V2"
  check "  ... no build, run or network for $V2" bash -c '! grep -qE "docker (build|run|network create)" "$1"' _ "$L/docker"
  check "  ... $V1's containers untouched" test "$(cat "$ST/docker/containers/fedhub-$V1")" = true
  run_fh --check; expect_rc 0 "$V1 still reported installed"
}

test_docker_upgrade_carries_state() {
  docker_install "$V1"; expect_rc 0 "install $V1"
  local o n pw1
  o=$(fhd "$V1"); n=$(fhd "$V2")
  pw1=$(yget "$o/configs/federation-hub-broker.yml" dbPassword)
  check "credentials copy saved, 0600" test "$(stat -c %a "$FEDHUB_DOCKER_BASE/.fedhub-db-credentials")" = 600
  touch "$FEDHUB_DOCKER_DB_DIR/WiredTiger"   # the database now holds data
  rm -f "$ST/docker/containers/"*            # what the refusal tells the user to do
  : > "$L/calls"
  docker_install "$V2"; expect_rc 0 "upgrade to $V2 after removing $V1's containers"
  check "same CA" cmp -s "$o/certs/files/ca.pem" "$n/certs/files/ca.pem"
  check "same certificate passwords" cmp -s "$o/certs/.fedhub-cert-passwords" "$n/certs/.fedhub-cert-passwords"
  check "admin p12 carried" cmp -s "$o/certs/files/fedhub-admin.p12" "$n/certs/files/fedhub-admin.p12"
  check "no new CA or certificates minted" bash -c '! grep -qE "makeRootCa|makeCert" "$1"' _ "$L/calls"
  check "authorised admins carried" cmp -s "$o/authorized_users.yml" "$n/authorized_users.yml"
  check "federation policy carried" cmp -s "$o/ui_generated_policy.json" "$n/ui_generated_policy.json"
  check "database password carried (the existing user's)" test "$(yget "$n/configs/federation-hub-broker.yml" dbPassword)" = "$pw1"
  check "new containers running" bash -c '[ "$(cat "$1/fedhub-$2")" = true ] && [ "$(cat "$1/fedhub-db-$2")" = true ]' _ "$ST/docker/containers" "$V2"
  check "no password in the output" lacks "$pw1"
  run_fh --check; expect_rc 0 "--check after the upgrade"
}

test_docker_reinstall_reuses_db_password() {
  docker_install "$V2"; expect_rc 0 "install"
  local b pw
  b=$(fhd "$V2")/configs/federation-hub-broker.yml
  pw=$(yget "$b" dbPassword)
  touch "$FEDHUB_DOCKER_DB_DIR/WiredTiger"
  # Containers and the release folder gone; the database folder stays.
  rm -f "$ST/docker/containers/"*; rm -rf "${FEDHUB_DOCKER_BASE:?}/$V2"
  docker_install "$V2"; expect_rc 0 "re-install with a fresh release folder"
  check "the saved password, not a new one" test "$(yget "$b" dbPassword)" = "$pw"
  check "says it restored the credentials" has "database credentials of the existing database restored"
}

test_docker_unknown_db_password() {
  mkdir -p "$FEDHUB_DOCKER_DB_DIR"; touch "$FEDHUB_DOCKER_DB_DIR/WiredTiger"
  docker_install "$V2"; expect_rc 1 "data in the database folder, no known password: stops"
  check "  ... explains" has "already holds a database"
  check "  ... the DB container was not started" bash -c '! grep -q "run .*--name fedhub-db-" "$1"' _ "$L/docker"
  check "  ... no random password written" test -z "$(yget "$(fhd "$V2")/configs/federation-hub-broker.yml" dbPassword)"
}

test_docker_fresh_random_password() {
  docker_install "$V2"; expect_rc 0 "fresh install"
  local b pw; b=$(fhd "$V2")/configs/federation-hub-broker.yml
  pw=$(yget "$b" dbPassword)
  check "random 32-hex password" grep -qE '^dbPassword: "[0-9a-f]{32}"$' "$b"
  check "saved copy matches" grep -qxF "dbPassword: \"$pw\"" "$FEDHUB_DOCKER_BASE/.fedhub-db-credentials"
  check "password not printed" lacks "$pw"
  run_fh; expect_rc 0 "re-run"
  check "re-run: nothing fixed" lacks "fixed:"
}

test_docker_port_check_first() {
  echo 9101 > "$ST/ports-up"
  docker_install "$V2"; expect_rc 1 "port 9101 taken: stops"
  check "  ... names the port" has "port 9101 is already in use"
  check "  ... before any container or network" bash -c '! grep -qE "docker (run|network create)" "$1"' _ "$L/docker"
}

test_docker_certs_when_hub_exits() {
  touch "$ST/hub-exits"
  docker_install "$V2"; expect_rc 0 "hub exits without its keystore: certificates made anyway"
  local f; f=$(fhd "$V2")/certs/files
  check "server keystore made" test -s "$f/fh.example.test.jks"
  check "in a temporary container (sleep entrypoint, same mount)" grep -q "run -d --rm --name c4raven-fedhub-certs-$V2 --entrypoint sleep -v $FEDHUB_DOCKER_BASE/$V2/tak:/opt/tak:z fedhub:$V2 infinity" "$L/docker"
  check "temporary container removed" grep -qx "c4raven-fedhub-certs-$V2" "$L/docker-rm"
  check "hub running afterwards" test "$(cat "$ST/docker/containers/fedhub-$V2")" = true
  check "warned" has "making the certificates in a temporary container"
}

test_docker_check_needs_running() {
  docker_install "$V2"; expect_rc 0 "install"
  run_fh --check; expect_rc 0 "--check while running"
  echo false > "$ST/docker/containers/fedhub-$V2"
  run_fh --check; expect_rc 3 "--check: hub container stopped -> not installed"
  echo true > "$ST/docker/containers/fedhub-$V2"; echo false > "$ST/docker/containers/fedhub-db-$V2"
  run_fh --check; expect_rc 3 "--check: DB container stopped -> not installed"
}

test_docker_snap() {
  touch "$ST/snap-docker"
  docker_install "$V2"; expect_rc 1 "snap Docker, no usable podman: stops"
  check "  ... says why and what to do" bash -c 'grep -q "snap package" <<< "$1" && grep -q "snap remove docker" <<< "$1"' _ "$OUT"
  check "  ... nothing unpacked" test ! -e "$FEDHUB_DOCKER_BASE/$V2"
  (load_libs; PATH=$T/snapbin:$PATH; mkdir -p "$T/snapbin"; rm -f "$ST/snap-docker"
   printf '#!/bin/sh\n' > "$T/snapbin/docker"; chmod +x "$T/snapbin/docker"
   fh_docker_is_snap) && fail_ "a docker outside /snap with no snap is not snap" || ok_ "a docker outside /snap with no snap is not snap"
  add_podman; touch "$ST/snap-docker"; : > "$L/docker"
  docker_install "$V2"; expect_rc 0 "snap Docker beside podman: podman is used"
  check "  ... not Docker" bash -c '! grep -qE "^docker (run|build)" "$1"' _ "$L/docker"
}

# ---- podman ------------------------------------------------------------------------------
test_podman_e2e() {
  set_os rocky 9 "rhel centos fedora"; use_podman
  docker_install "$V2"; expect_rc 0 "install with podman on Rocky 9"
  local f=$FEDHUB_DOCKER_BASE/$V2/docker u=$SYSTEMD_DIR/fedhub-containers.service
  check "nothing installed or replaced (no docker-ce)" bash -c '! grep -qs docker "$1"' _ "$L/dnf"
  check "base images by their full names" bash -c 'grep -qx "FROM docker.io/library/mongo:6.0" "$1/Dockerfile.fedhub-db.podman" && grep -qx "FROM docker.io/library/eclipse-temurin:17-jammy" "$1/Dockerfile.fedhub.podman"' _ "$f"
  check "the release's Dockerfile untouched" grep -qx "FROM mongo:6.0" "$f/Dockerfile.fedhub-db"
  check "online: package steps kept" grep -q "apt-get install" "$f/Dockerfile.fedhub.podman"
  check "local images as localhost/..." grep -q "run .*localhost/fedhub:$V2\$" "$L/podman"
  check "the updater's lock is not left with a container" test ! -e "$L/lock-leak"
  check "SELinux labels on the mounts" grep -q -- "-v $FEDHUB_DOCKER_BASE/$V2/tak:/opt/tak:z" "$L/podman"
  check "database by name on the hub's network" grep -q -- "--network fedhub-$V2 --network-alias hub-db --name fedhub-db-$V2" "$L/podman"
  check "boot unit: database first, then the hub" test "$(grep -oE 'start fedhub.*' "$u" | tr '\n' ' ')" = "start fedhub-db-$V2 start fedhub-$V2 "
  check "  ... enabled" test -e "$ST/enabled/fedhub-containers"
  check "  ... waits for the database in between" bash -c 'grep -A1 "start fedhub-db-" "$1" | grep -q "exec fedhub-db-.*/dev/tcp/127.0.0.1/27017"' _ "$u"
  run_fh --check; expect_rc 0 "--check"
  run_fh; expect_rc 0 "re-run"; check "re-run: nothing fixed" lacks "fixed:"
  docker_install "$V1"; expect_rc 1 "another release is refused"
  check "  ... with the podman command" has "sudo podman rm -f"
}

test_podman_docker_emulation() {
  set_os rocky 9 "rhel centos fedora"; use_podman
  printf '#!/bin/sh\nexec podman "$@"\n' > "$S/docker"; chmod +x "$S/docker"
  docker_install "$V2"; expect_rc 0 "podman-docker installed: podman is used"
  check "  ... by its own name" has "podman present"
}

test_engine_choice() {
  local e
  e() { (load_libs; MODE=${1:-docker}; fh_engine_detect; echo "$FH_ENGINE"); }
  mkdir -p "$FEDHUB_DOCKER_BASE"
  check "only docker" test "$(e)" = docker
  add_podman
  check "both, docker running: docker" test "$(e)" = docker
  touch "$ST/docker-down"; check "both, docker stopped: docker (it may hold a hub)" test "$(e)" = docker
  check "  ... asked for podman: can't tell, so neither" test -z "$(RAVEN_FEDHUB_ENGINE=podman e)"
  rm "$ST/docker-down"; check "asked for podman, no hub in docker: podman" test "$(RAVEN_FEDHUB_ENGINE=podman e)" = podman
  echo true > "$ST/docker/containers/fedhub-$V2"
  check "both, the hub's containers in docker: docker" test "$(e)" = docker
  check "  ... even when asked for podman" test "$(RAVEN_FEDHUB_ENGINE=podman e)" = docker
  echo true > "$ST/podman/containers/fedhub-$V2"; check "hub containers in both: neither" test -z "$(e)"
  rm "$ST/docker/containers/"*; echo true > "$ST/podman/containers/fedhub-$V2"
  check "both, the hub's containers in podman: podman" test "$(e)" = podman
  check "  ... even when asked for docker" test "$(RAVEN_FEDHUB_ENGINE=docker e)" = podman
  touch "$ST/docker-down"; check "  ... docker stopped, nothing remembered: can't tell" test -z "$(e)"
  rm "$ST/podman/containers/"*
  rm "$S/docker"; echo 3.4.4 > "$ST/podman-version"
  check "podman 3 can't run the Docker release" test -z "$(e)"
  check "  ... but can run the .deb hub's database" test "$(e deb)" = podman
}

# A hub from an updater that remembered no engine: those only knew Docker.
old_docker_hub() {
  docker_install "$1"; expect_rc 0 "a hub in Docker"
  sed -i '/^RAVEN_FEDHUB_ENGINE=/d' "$RAVEN_HOME/.install-answers"
  rm -f "$FEDHUB_DOCKER_DB_DIR/.c4raven-mongodb-version"
  touch "$FEDHUB_DOCKER_DB_DIR/WiredTiger"
  add_podman; : > "$L/podman"
}
no_podman_hub() { check "  ... no hub in podman" bash -c '! grep -qE "^podman (run|build)" "$1"' _ "$L/podman"; }

test_docker_stopped_keeps_engine() {
  old_docker_hub "$V2"
  rm -f "$ST/active/docker"; touch "$ST/docker-down" "$ST/fail-docker"
  run_fh --check; expect_rc 3 "Docker stopped, podman here: --check"
  run_fh; expect_rc 1 "Docker won't start: stops"
  check "  ... says so" has "docker would not start"; no_podman_hub
  rm "$ST/fail-docker"
  run_fh; expect_rc 0 "Docker starts: re-run"
  check "  ... same hub" bash -c '[ "$(grep -c "^docker run .*--name fedhub-db" "$1")" = 1 ]' _ "$L/docker"; no_podman_hub
  check "  ... remembered" grep -qx RAVEN_FEDHUB_ENGINE=docker "$RAVEN_HOME/.install-answers"
  rm "$S/docker"
  run_fh; expect_rc 1 "Docker removed: stops"
  check "  ... names it" has "belong to docker"; no_podman_hub
}

test_docker_hub_asked_for_podman() {
  old_docker_hub "$V1"
  export RAVEN_FEDHUB_ENGINE=podman
  docker_install "$V2"; expect_rc 1 "newer release, podman asked for: refused as another release"
  check "  ... with Docker's command" has "sudo docker rm -f"; no_podman_hub
  touch "$ST/docker-down"; rm -f "$ST/active/docker"
  docker_install "$V2"; expect_rc 1 "  ... the same with Docker stopped"; no_podman_hub
  rm "$ST/docker/containers/"*; : > "$L/docker"
  FH_TEST_MONGO=8.0 docker_install "$V2"; expect_rc 1 "old containers removed, another MongoDB version: stops"
  check "  ... names both versions" bash -c 'grep -q "MongoDB 6.0.*MongoDB 8.0" <<< "$1"' _ "$OUT"
  check "  ... nothing started" bash -c '! grep -q "^docker run" "$1"' _ "$L/docker"
  rm -rf "${FEDHUB_DOCKER_BASE:?}/$V2"
  docker_install "$V2"; expect_rc 0 "the same MongoDB version: upgrades, in Docker"; no_podman_hub
}

test_podman_offline_images() {
  set_os rocky 9 "rhel centos fedora"; use_podman
  export RAVEN_OFFLINE_INSTALL=1 RAVEN_FEDHUB_IMAGES=$T/images; mkdir -p "$T/images"
  touch "$T/images/docker.io_library_mongo_6.0.tar"
  docker_install "$V2"; expect_rc 1 "a base image missing from the bundle: stops"
  check "  ... names it" has "docker.io/library/eclipse-temurin:17-jammy"
  touch "$T/images/docker.io_library_eclipse-temurin_17-jammy.tar"
  docker_install "$V2"; expect_rc 0 "all base images in the bundle: installs"
  check "  ... no package steps" bash -c '! grep -q apt "$1"' _ "$FEDHUB_DOCKER_BASE/$V2/docker/Dockerfile.fedhub.podman"
  check "  ... nothing pulled" bash -c '! grep -q "^podman pull" "$1"' _ "$L/podman"
}

test_docker_offline_images() {
  export RAVEN_OFFLINE_INSTALL=1 RAVEN_FEDHUB_IMAGES=$T/images; mkdir -p "$T/images"
  touch "$T/images/docker.io_library_mongo_6.0.tar" "$T/images/docker.io_library_eclipse-temurin_17-jammy.tar"
  docker_install "$V2"; expect_rc 0 "offline bundle with Docker: installs from its images"
  check "  ... nothing pulled, no package steps" bash -c '! grep -q "^docker pull" "$1" && ! grep -q apt "$2"' _ "$L/docker" "$FEDHUB_DOCKER_BASE/$V2/docker/Dockerfile.fedhub.podman"
}

# ---- no AVX: MongoDB 4.4 -------------------------------------------------------------------
no_avx_release() {  # no_avx_release ENGINE
  local b c
  set_cpu no-avx
  docker_install "$V2"; expect_rc 0 "no AVX, $1: installs"
  b=$(fhd "$V2")/configs/federation-hub-broker.yml
  check "  ... says MongoDB 4.4, plainly" has "no longer gets security fixes"
  check "  ... mongo:4.4 with a password, on the hub's network only" bash -c 'grep -- "c4raven.mongo=4.4" "$1" | grep -- "--network-alias hub-db" | grep -v -- " -p " | grep -q "library/mongo@sha256:4be76f674fc4b27859816811b8baa3c51830eb1dbf4ca81a51e26b79edd662ef mongod --auth"' _ "$L/$1"
  check "  ... pulled by its pinned digest" grep -q "^$1 pull docker.io/library/mongo@sha256:4be76f674fc4b27859816811b8baa3c51830eb1dbf4ca81a51e26b79edd662ef\$" "$L/$1"
  check "  ... the release's MongoDB image is not built" bash -c '! grep -q "build .*fedhub-db" "$1"' _ "$L/$1"
  check "  ... its own folder; the release's is not created" bash -c 'grep -q -- "-v $FEDHUB_MONGO44_BASE/db:/data/db:z" "$1" && [ ! -e "$FEDHUB_DOCKER_DB_DIR" ]' _ "$L/$1"
  check "  ... the hub's user logs in" test "$(yget "$b" dbPassword)" = "$(cat "$ST/mongo44-user")"
  check "  ... password not on a command line or in the output" bash -c '! grep -qF "$1" "$2" && ! grep -qF "$1" <<< "$3"' _ "$(cat "$ST/mongo44-user")" "$L/$1" "$OUT"
  run_fh; expect_rc 0 "re-run"; check "re-run: nothing fixed" lacks "fixed:"
  set_cpu avx; c=$(grep -c "^$1 run" "$L/$1")
  run_fh; expect_rc 0 "the machine gets a CPU with AVX: re-run"
  check "  ... still MongoDB 4.4, same container and data" bash -c '[ "$(grep -c "^$1 run" "$2")" = "$3" ] && ! grep -q "build .*fedhub-db" "$2"' _ "$1" "$L/$1" "$c"
  check "  ... nothing changed" lacks "fixed:"
}
test_docker_no_avx() { no_avx_release docker; }
test_docker_no_avx_offline() {
  export RAVEN_OFFLINE_INSTALL=1 RAVEN_FEDHUB_IMAGES=$T/images; mkdir -p "$T/images"
  touch "$T/images/docker.io_library_eclipse-temurin_17-jammy.tar"
  set_cpu no-avx
  docker_install "$V2"; expect_rc 1 "no AVX, offline, mongo:4.4 not in the bundle: stops"
  check "  ... names the bundle's file" has "docker.io_library_mongo_4.4.tar"
  touch "$T/images/docker.io_library_mongo_4.4.tar"
  docker_install "$V2"; expect_rc 0 "no AVX, offline, mongo:4.4 in the bundle: installs"
  check "  ... loaded from the bundle, nothing pulled" bash -c 'grep -q "^docker load -i .*docker.io_library_mongo_4.4.tar" "$1" && ! grep -q "^docker pull" "$1"' _ "$L/docker"
  check "  ... run by the tag it was saved under" grep -q "c4raven.mongo=4.4 .*docker.io/library/mongo:4.4 mongod --auth" "$L/docker"
}
test_podman_no_avx() { set_os rocky 9 "rhel centos fedora"; use_podman; no_avx_release podman; }

test_docker_lost_avx() {
  docker_install "$V2"; expect_rc 0 "install with AVX"
  touch "$FEDHUB_DOCKER_DB_DIR/WiredTiger"; set_cpu no-avx
  cp -r "$RAVEN_HOME" "$T/before"; : > "$L/docker"
  run_fh; expect_rc 1 "moved to a CPU without AVX: stops"
  check "  ... says where the data is and what it needs" bash -c 'grep -qF "$FEDHUB_DOCKER_DB_DIR" <<< "$1" && grep -q "needs a CPU with AVX" <<< "$1" && grep -q "\"host\"" <<< "$1"' _ "$OUT"
  check "  ... nothing changed" bash -c 'diff -r "$1" "$2" && ! grep -qE "docker (run|stop|rename|pull|build)" "$3" && [ ! -e "$FEDHUB_MONGO44_BASE" ]' _ "$RAVEN_HOME" "$T/before" "$L/docker"
  docker_install "$V2"; expect_rc 1 "  ... the same with the release file given"
  run_fh --check; expect_rc 0 "--check still works"
  check "  ... and says so" has "needs a CPU with AVX"
  OUT=$(FEDHUB_SCRIPT=$REPO/install-fedhub.sh bash -c 'set -e; . "$1/lib/common.sh"; fedhub_section raven; print_summary; echo went on' _ "$REPO" 2>&1)
  check "update.sh's Federation Hub step reports it" has "can't run on this CPU"
  check "  ... and carries on" has "went on"
  RAVEN_FEDHUB_NEW_DATABASE=1 run_fh; expect_rc 0 "RAVEN_FEDHUB_NEW_DATABASE=1: installs"
  check "  ... says the old database stays as it is" has "holds a database from a newer MongoDB"
  check "  ... old container kept under another name" bash -c 'ls "$1"/old-fedhub-db-* >/dev/null' _ "$ST/docker/containers"
  check "  ... 4.4 never gets the old folder" bash -c '! grep "c4raven.mongo=4.4" "$1" | grep -q "$FEDHUB_DOCKER_DB_DIR"' _ "$L/docker"
  check "  ... and takes its place" test "$(cat "$ST/docker/containers/fedhub-db-$V2")" = true
  mv "$FEDHUB_MONGO44_BASE" "$T/moved"; set_cpu avx
  run_fh; expect_rc 0 "AVX again and the 4.4 folder moved away: re-run"
  check "  ... the release's own MongoDB on its own folder" bash -c 'tail -n 60 "$1" | grep -q "run .*-v $FEDHUB_DOCKER_DB_DIR:/var/lib/mongodb:z"' _ "$L/docker"
}

# ---- .deb --------------------------------------------------------------------------------
deb_install() {
  DEB=$(make_deb "$T/rel" 5.8-RELEASE75)
  run_fh --artifact "$DEB" --host fh.example.test "$@"
}

test_deb_trixie_no_java17() {
  set_os debian trixie
  echo openjdk-17-jdk > "$ST/deb-depends"; touch "$ST/apt-none-openjdk-17-jdk"
  deb_install; expect_rc 1 "Debian 13: no openjdk-17-jdk -> stops"
  check "  ... points at the Docker zip" bash -c 'grep -q "openjdk-17-jdk" <<< "$1" && grep -q "Docker release" <<< "$1"' _ "$OUT"
  check "  ... before MongoDB or the package" bash -c '! grep -qE "install .*(mongodb-org|\.deb)" "$1" && [ ! -e "$2/mongodb-org-7.0.list" ]' _ "$L/apt" "$APT_SOURCES_DIR"
  check "  ... refreshed the lists once first" grep -q "apt-get update" "$L/apt"
  rm "$ST/apt-none-openjdk-17-jdk"
  deb_install; expect_rc 0 "with openjdk-17-jdk available it installs"
}

test_deb_debian_arm64() {
  set_os debian bookworm; export FEDHUB_ARCH=arm64
  deb_install; expect_rc 1 "arm64 Debian: stops"
  check "  ... says amd64 only, not AVX" bash -c 'grep -q "amd64 only" <<< "$1" && ! grep -q AVX <<< "$1"' _ "$OUT"
  check "  ... mentions ARMv8.2-A for Ubuntu arm64" has "ARMv8.2-A"
  check "  ... nothing installed" bash -c '[ ! -s "$1" ] || ! grep -q "install" "$1"' _ "$L/apt"
}

test_deb_ubuntu_arm64() {
  export FEDHUB_ARCH=arm64; touch "$ST/mongo-install-fails"
  deb_install; expect_rc 1 "Ubuntu arm64, mongodb-org fails"
  check "repo line for arm64" grep -q 'arch=arm64 ' "$APT_SOURCES_DIR/mongodb-org-8.0.list"
  check "error mentions ARMv8.2-A, not AVX" bash -c 'grep -q "ARMv8.2-A" <<< "$1" && ! grep -q AVX <<< "$1"' _ "$OUT"
  rm "$ST/mongo-install-fails"
  deb_install; expect_rc 0 "then installs"
}

test_deb_mongo_login() {
  deb_install; expect_rc 0 "install"
  check "configure.sh ran once" test "$(grep -c configure "$L/calls")" = 1
  check "password never on mongosh's command line" bash -c '! grep -q generatedpw "$1"' _ "$L/mongosh"
  check "nor in the output" lacks generatedpw
  : > "$L/calls"
  run_fh; expect_rc 0 "re-run"
  check "re-run: login works, configure.sh not run" bash -c '! grep -q configure "$1"' _ "$L/calls"
  # The user was never created (mongod was slow when configure.sh ran).
  rm "$ST/mongo-user"
  run_fh; expect_rc 0 "missing database user: re-run heals it"
  check "  ... by running configure.sh again" grep -q configure "$L/calls"
  check "  ... warned first" has "can't log in to MongoDB"
}

test_deb_mongo_login_fails() {
  printf 'someoneelses' > "$ST/mongo-user"   # the user exists with another password
  deb_install; expect_rc 1 "user exists with another password: stops"
  check "  ... explains" has "still can't log in"
  check "  ... no password shown" bash -c '! grep -qE "generatedpw|someoneelses" <<< "$1"' _ "$OUT"
  rm "$ST/mongo-user"; touch "$ST/mongo-down"
  deb_install; expect_rc 1 "mongod not answering: stops"
  check "  ... says so" has "not answering"
}

test_deb_mongosh_required() {
  rm "$S/fake-mongosh"
  deb_install; expect_rc 0 "mongosh missing: installed (mongodb-mongosh)"
  check "  ... via apt" grep -q "install -y -q mongodb-mongosh" "$L/apt"
  rm "$S/fake-mongosh"; touch "$ST/no-mongosh-pkg"
  run_fh; expect_rc 1 "mongosh can't be installed: stops"
  check "  ... names it" has "mongosh is not installed"
}

test_deb_generator_unit() {
  echo /run/systemd/generator.late/federation-hub.service > "$ST/fragment"
  check "lib/fedhub.sh's fh_unit_exists is fooled by the generated unit" bash -c '. "$1/lib/common.sh"; . "$1/lib/fedhub.sh"; fh_unit_exists federation-hub' _ "$REPO"
  deb_install; expect_rc 0 "install with only a SysV-generated unit"
  local u=$SYSTEMD_DIR/federation-hub.service
  check "real unit written" test -f "$u"
  check "supervised: wait -n then fail, Restart=on-failure" bash -c 'grep -q "& wait -n; exit 1\"$" "$1" && grep -qx "Restart=on-failure" "$1"' _ "$u"
  check "no RemainAfterExit" bash -c '! grep -q RemainAfterExit "$1"' _ "$u"
  run_fh --check
  check "--check counts the written unit (installed, whatever Raven's wiring)" has "Federation Hub: installed (deb"
}

test_deb_mongod_enabled() {
  printf '#!/bin/sh\nexit 0\n' > "$S/fake-mongod"; chmod +x "$S/fake-mongod"
  touch "$ST/active/mongod"   # running, started by hand, not enabled
  deb_install; expect_rc 0 "install"
  check "mongod enabled" test -e "$ST/enabled/mongod"
  check "  ... reported" has "enabled mongod"
}

test_deb_dead_hub_restarted() {
  deb_install; expect_rc 0 "install"
  : > "$L/restarts"
  touch "$ST/substate-exited"
  run_fh; expect_rc 0 "'active (exited)' hub"
  check "  ... restarted" grep -qx federation-hub "$L/restarts"
  : > "$L/restarts"
  touch "$ST/ports-down" "$ST/heal-on-restart"
  run_fh; expect_rc 0 "running but not listening"
  check "  ... restarted once" test "$(grep -c federation-hub "$L/restarts")" = 1
  check "  ... reported" has "running but not listening"
  : > "$L/restarts"; rm -f "$ST/heal-on-restart"; touch "$ST/ports-down"
  run_fh; expect_rc 1 "still not listening after the restart: fails with the journal"
  check "  ... journal shown" grep -q 'journalctl -u federation-hub' "$L/journalctl"
}

# The unit 04-finish-and-start.sh used to write: plain `wait`, RemainAfterExit,
# no Restart= -- a killed hub stays down.
write_old_unit() {
  cat > "$SYSTEMD_DIR/federation-hub.service" <<EOF
[Unit]
Description=Federation Hub Service
After=network.target mongod.service
Requires=mongod.service

[Service]
Type=simple
WorkingDirectory=$FEDHUB_ROOT/scripts
ExecStart=/bin/bash -c "./federation-hub-policy.sh & ./federation-hub-plugin-manager.sh & ./federation-hub-ui.sh & ./federation-hub-broker.sh & wait"
RemainAfterExit=yes
User=$ME

[Install]
WantedBy=multi-user.target
EOF
}

test_deb_old_unit_upgraded() {
  deb_install; expect_rc 0 "install"
  local u=$SYSTEMD_DIR/federation-hub.service
  write_old_unit
  run_fh --check
  check "--check notes the old unit" has "does not restart Federation Hub if it dies"
  check "  ... and names --repair-unit" has "--repair-unit"
  local rc_check=$RC
  : > "$L/restarts"
  RAVEN_FEDHUB_SKIP=1 run_fh --repair-unit; expect_rc 0 "--repair-unit (even with RAVEN_FEDHUB_SKIP=1)"
  check "  ... Restart=on-failure now" grep -qx "Restart=on-failure" "$u"
  check "  ... supervised wait -n" grep -q "& wait -n; exit 1\"$" "$u"
  check "  ... no RemainAfterExit" bash -c '! grep -q RemainAfterExit "$1"' _ "$u"
  check "  ... old unit backed up" bash -c 'ls "$1".bak-* >/dev/null 2>&1 && grep -q RemainAfterExit "$1".bak-*' _ "$u"
  check "  ... hub not restarted" bash -c '! grep -q federation-hub "$1"' _ "$L/restarts"
  check "  ... reported" has "upgraded federation-hub.service"
  run_fh --check
  check "--check: no note any more" lacks "does not restart Federation Hub"
  check "  ... same exit code as before" test "$RC" = "$rc_check"
  run_fh --repair-unit; expect_rc 0 "--repair-unit again"
  check "  ... nothing to do" has "nothing to do"
  check "  ... one backup only" test "$(ls "$u".bak-* | wc -l)" = 1
  write_old_unit; rm -f "$u".bak-*
  deb_install; expect_rc 0 "a full re-run"
  check "  ... also upgrades the old unit" grep -qx "Restart=on-failure" "$u"
}

test_deb_custom_unit_kept() {
  deb_install; expect_rc 0 "install"
  local u=$SYSTEMD_DIR/federation-hub.service
  write_old_unit; printf 'Restart=always\n' >> "$u"
  cp "$u" "$T/custom"
  run_fh --repair-unit; expect_rc 0 "--repair-unit on a unit that already has Restart="
  check "  ... left exactly as it was" cmp -s "$u" "$T/custom"
}

test_deb_no_avx() {
  set_cpu no-avx; add_podman; touch "$ST/docker-down"
  deb_install; expect_rc 0 "no AVX, .deb hub: installs"
  local u=$SYSTEMD_DIR/federation-hub.service b=$FEDHUB_ROOT/configs/federation-hub-broker.yml n
  check "  ... no mongodb-org" bash -c '! grep -q mongodb-org "$1"' _ "$L/apt"
  check "  ... MongoDB 4.4 on 127.0.0.1 only, with a password" grep -q -- "--network host --name fedhub-mongodb .*library/mongo@sha256:4be76f674fc4b27859816811b8baa3c51830eb1dbf4ca81a51e26b79edd662ef mongod --auth --quiet --bind_ip 127.0.0.1 --port 27117" "$L/podman"
  check "  ... the hub is pointed at it" test "$(yget "$b" dbHost):$(yget "$b" dbPort)" = 127.0.0.1:27117
  check "  ... and its user logs in" test "$(yget "$b" dbPassword)" = "$(cat "$ST/mongo44-user")"
  check "  ... starts at boot" bash -c 'grep -q "ExecStart=.*podman start fedhub-mongodb" "$1/fedhub-mongodb.service" && [ -e "$2/enabled/fedhub-mongodb" ]' _ "$SYSTEMD_DIR" "$ST"
  check "  ... before the hub, which does not need mongod" bash -c 'grep -q "^Wants=fedhub-mongodb.service" "$1" && grep -q "^After=.* fedhub-mongodb.service" "$1" && grep -q "^ExecStartPre=.*/dev/tcp/127.0.0.1/27117" "$1" && ! grep -q "[^-]mongod.service" "$1"' _ "$u"
  run_fh; expect_rc 0 "re-run"; check "re-run: nothing fixed" lacks "fixed:"
  mv "$FEDHUB_MONGO44_BASE" "$T/moved44"
  run_fh; expect_rc 0 "the 4.4 folder moved away, still no AVX: re-run"
  check "  ... a new container on a new folder, the old one kept" bash -c '[ -e "$1/db/WiredTiger" ] && ls "$2"/old-fedhub-mongodb-* >/dev/null' _ "$FEDHUB_MONGO44_BASE" "$ST/podman/containers"
  set_cpu avx; run_fh; expect_rc 0 "AVX now: re-run"
  check "  ... keeps its database" bash -c '! grep -q mongodb-org "$1"' _ "$L/apt"
  check "  ... nothing changed" lacks "fixed:"
  mv "$FEDHUB_MONGO44_BASE" "$T/moved"
  run_fh; expect_rc 0 "the 4.4 folder moved away: the packaged MongoDB"
  check "  ... installed" grep -q mongodb-org "$L/apt"
  check "  ... the hub points at it" test "$(yget "$b" dbHost):$(yget "$b" dbPort)" = localhost:27017
  check "  ... the unit too" bash -c 'grep -qx "Requires=mongod.service" "$1" && ! grep -q "fedhub-mongodb\|ExecStartPre" "$1"' _ "$u"
}

test_deb_lost_avx() {
  deb_install; expect_rc 0 "install with AVX"
  mkdir -p "$FEDHUB_MONGO_DATA"; touch "$FEDHUB_MONGO_DATA/WiredTiger"
  set_cpu no-avx; rm -f "$ST/active/mongod"; add_podman; touch "$ST/docker-down"
  cp "$SYSTEMD_DIR/federation-hub.service" "$T/unit"; : > "$L/apt"
  run_fh; expect_rc 1 "the .deb hub's machine lost AVX: stops"
  check "  ... names the data folder" has "$FEDHUB_MONGO_DATA"
  check "  ... nothing installed" test ! -s "$L/apt"
  run_fh --repair-unit; check "--repair-unit doesn't switch databases" cmp -s "$T/unit" "$SYSTEMD_DIR/federation-hub.service"
  RAVEN_FEDHUB_NEW_DATABASE=1 run_fh; expect_rc 0 "RAVEN_FEDHUB_NEW_DATABASE=1: installs with MongoDB 4.4"
  check "  ... the old folder untouched" test "$(ls "$FEDHUB_MONGO_DATA")" = WiredTiger
  run_fh; expect_rc 0 "later runs don't need the setting"
}

test_deb_no_avx_running_mongod() {
  set_cpu no-avx; printf '#!/bin/sh\nexit 0\n' > "$S/fake-mongod"; chmod +x "$S/fake-mongod"
  touch "$ST/active/mongod"
  deb_install; expect_rc 0 "no AVX but a mongod that runs: used as it is"
  check "  ... no container" test ! -e "$L/docker"
}

test_deb_no_avx_wrong_password() {
  set_cpu no-avx; printf other > "$ST/mongo44-user"
  deb_install; expect_rc 1 "4.4 refuses the hub's user: stops"
  check "  ... explains" has "refuses the user"
}

test_repair_unit_needs_deb() {
  run_fh --repair-unit; expect_rc 1 "--repair-unit with no .deb install"
  check "  ... says it is for .deb and .rpm installs" has "for .deb and .rpm installs"
}

# ---- .rpm (Rocky / Alma / RHEL) ------------------------------------------------------------
RPMV=5.8-RELEASE104
rpm_install() {  # rpm_install [VERSION [args]]
  local v=${1:-$RPMV}; shift 2>/dev/null || true
  RPM=$(make_rpm "$T/rel dir" "$v")
  run_fh --artifact "$RPM" --host fh.example.test "$@"
}

test_rpm_e2e() {
  set_rocky; touch "$ST/no-java"
  # firewalld on, 9100-9102 closed.
  printf '#!/bin/bash\necho "firewall-cmd $*" >> "$L/firewall"\ncase "$*" in --state) exit 0 ;; *--query-port*) exit 1 ;; esac\nexit 0\n' > "$S/firewall-cmd"
  rpm_install; expect_rc 0 "rpm install on Rocky 9"
  local repo=$YUM_REPOS_DIR/mongodb-org-8.0.repo key=$T/rpm-gpg/RPM-GPG-KEY-mongodb-server-8.0 u=$SYSTEMD_DIR/federation-hub.service
  check "MongoDB 8.0 yum repo for redhat/9 x86_64" grep -qx 'baseurl=https://repo.mongodb.org/yum/redhat/9/mongodb-org/8.0/x86_64/' "$repo"
  check "  ... checked against the local, pinned key only" bash -c 'grep -qx "gpgcheck=1" "$1" && grep -qx "gpgkey=file://$2" "$1" && ! grep -q "gpgkey=http" "$1"' _ "$repo" "$key"
  check "  ... the key from pgp.mongodb.com/server-8.0.asc" bash -c 'grep -q "https://pgp.mongodb.com/server-8.0.asc" "$1" && [ -s "$2" ]' _ "$L/calls" "$key"
  check "dnf: java-17-openjdk-headless, mongodb-org, then the rpm (one absolute argument)" bash -c 'j=$(grep -n "install -y -q java-17-openjdk-headless$" "$1" | cut -d: -f1); m=$(grep -n "install -y -q mongodb-org$" "$1" | cut -d: -f1); r=$(grep -nF "install -y -q $2" "$1" | cut -d: -f1); [ -n "$j" ] && [ -n "$m" ] && [ -n "$r" ] && [ "$m" -lt "$r" ]' _ "$L/dnf" "$RPM"
  check "no apt or dpkg" bash -c '[ ! -e "$1/apt" ]' _ "$L"
  check "configure.sh ran (database user)" grep -qx configure "$L/calls"
  check "the package's unsupervised unit replaced: Restart=on-failure, waits for mongod" bash -c 'grep -qx "Restart=on-failure" "$1" && grep -qx "Requires=mongod.service" "$1" && ! grep -q RemainAfterExit "$1"' _ "$u"
  check "  ... its unit kept as a backup" bash -c 'grep -q RemainAfterExit "$1".bak-*' _ "$u"
  check "UI port fix" grep -q 'Dserver.port=9105' "$FEDHUB_ROOT/scripts/federation-hub-ui.sh"
  check "hub started" test -e "$ST/active/federation-hub"
  check "firewalld opened 9100-9102/tcp" grep -q -- '--permanent --add-port=9100-9102/tcp' "$L/firewall"
  check "answers: MODE=rpm, VERSION" bash -c 'grep -qx RAVEN_FEDHUB_MODE=rpm "$1" && grep -qx "RAVEN_FEDHUB_VERSION=$2" "$1"' _ "$RAVEN_HOME/.install-answers" "$RPMV"
  check "summary: Mode rpm" has "Mode:            rpm (version $RPMV)"
  run_fh --check; expect_rc 0 "--check"
  check "  ... installed (rpm $RPMV), Raven connected" has "Federation Hub: installed (rpm $RPMV), Raven connected"
  check "  ... no old-unit note" lacks "does not restart"
  : > "$L/dnf"
  run_fh; expect_rc 0 "re-run without --artifact"
  check "  ... nothing fixed, dnf not called" bash -c '! grep -q "fixed:" <<< "$1" && [ ! -s "$2" ]' _ "$OUT" "$L/dnf"
  # Without the answers file (an older updater installed it): found by rpm -q.
  sed -i '/^RAVEN_FEDHUB_MODE=/d' "$RAVEN_HOME/.install-answers"
  run_fh --check; check "--check without RAVEN_FEDHUB_MODE: detected as rpm" has "installed (rpm $RPMV)"
}

test_rpm_aarch64() {
  set_rocky 9.4; export FEDHUB_ARCH=arm64
  rpm_install; expect_rc 0 "aarch64 Rocky"
  check "aarch64 repository" grep -qx 'baseurl=https://repo.mongodb.org/yum/redhat/9/mongodb-org/8.0/aarch64/' "$YUM_REPOS_DIR/mongodb-org-8.0.repo"
}

test_rpm_ppc64le() {
  set_rocky; export FEDHUB_ARCH=ppc64le
  rpm_install; expect_rc 1 "ppc64le: stops"
  check "  ... x86_64 and aarch64 only" has "x86_64 and aarch64 only"
  check "  ... before any repository or package" bash -c '[ ! -e "$1/mongodb-org-8.0.repo" ] && ! grep -qs "install" "$2"' _ "$YUM_REPOS_DIR" "$L/dnf"
}

test_rpm_bad_key() {
  set_rocky; touch "$ST/bad-mongo-key"
  rpm_install; expect_rc 1 "MongoDB key not the pinned one: stops"
  check "  ... says so" has "not the one expected"
  check "  ... no repository, no key, no mongodb-org" bash -c '[ ! -e "$1/mongodb-org-8.0.repo" ] && [ ! -e "$2" ] && ! grep -qs mongodb-org "$3"' _ "$YUM_REPOS_DIR" "$T/rpm-gpg" "$L/dnf"
}

test_rpm_upgrade() {
  set_rocky
  rpm_install 5.8-RELEASE92; expect_rc 0 "install RELEASE92"
  local u=$SYSTEMD_DIR/federation-hub.service
  : > "$L/restarts"
  # A newer rpm in Downloads alone is not applied (same as the .deb): --artifact is.
  make_rpm "$HOME/Downloads" "$RPMV" >/dev/null
  : > "$L/dnf"; run_fh; expect_rc 0 "newer rpm in Downloads, no --artifact"
  check "  ... not installed (upgrades take --artifact)" test ! -s "$L/dnf"
  rpm_install "$RPMV"; expect_rc 0 "--artifact RELEASE104: upgrade"
  check "  ... dnf installed it over the old one" grep -qF "install -y -q $RPM" "$L/dnf"
  check "  ... reported with the old version" has "installed takserver-fed-hub $RPMV (was 5.8-RELEASE92)"
  check "  ... the package's unit (written again by the upgrade) replaced again" bash -c 'grep -qx "Restart=on-failure" "$1" && ! grep -q RemainAfterExit "$1"' _ "$u"
  check "  ... UI port fix applied to the new script" grep -q 'Dserver.port=9105' "$FEDHUB_ROOT/scripts/federation-hub-ui.sh"
  check "  ... hub started again (the package stopped it)" test -e "$ST/active/federation-hub"
  check "  ... answers: new version" grep -qx "RAVEN_FEDHUB_VERSION=$RPMV" "$RAVEN_HOME/.install-answers"
  check "  ... certificates kept (no new CA)" test "$(grep -c makeRootCa "$L/calls")" = 1
  run_fh --check; check "--check: new version" has "installed (rpm $RPMV)"
  : > "$L/dnf"
  rpm_install 5.8-RELEASE92; expect_rc 1 "older rpm: refused"
  check "  ... names dnf downgrade" has "sudo dnf downgrade"
  check "  ... dnf not run" bash -c '! grep -q "install" "$1"' _ "$L/dnf"
  check "  ... still the new version" test "$(cat "$ST/rpm-version")" = "$RPMV"
  touch "$ST/dnf-noop"
  rpm_install 5.8-RELEASE200; expect_rc 1 "dnf installs nothing: stops"
  check "  ... says dnf did not install it" has "dnf did not install takserver-fed-hub 5.8-RELEASE200"
}

test_rpm_not_fedhub() {
  set_rocky
  local f; f=$(make_rpm "$T/x" 1.0-1 takserver)
  run_fh --artifact "$f" --host fh.example.test; expect_rc 1 "an rpm that is not takserver-fed-hub"
  check "  ... refused by its package name" has "not a Federation Hub .deb, .rpm or Docker release zip"
}

test_rpm_repair_unit() {
  set_rocky
  rpm_install; expect_rc 0 "install"
  write_old_unit
  run_fh --check; check "--check notes the old unit on an rpm hub" has "does not restart Federation Hub if it dies"
  run_fh --repair-unit; expect_rc 0 "--repair-unit on an rpm hub"
  check "  ... Restart=on-failure" grep -qx "Restart=on-failure" "$SYSTEMD_DIR/federation-hub.service"
}

test_rpm_selinux() {
  set_rocky; touch "$ST/selinux"
  mkdir -p "$FEDHUB_MONGO_DATA"
  rpm_install; expect_rc 0 "install with SELinux enforcing"
  check "persistent mongod_var_lib_t rule for the database folder" grep -qF "semanage fcontext -a -t mongod_var_lib_t $FEDHUB_MONGO_DATA(/.*)?" "$L/selinux"
  check "  ... then restorecon on it" grep -qx "restorecon -R $FEDHUB_MONGO_DATA" "$L/selinux"
  check "restorecon on the unit and the repo file" bash -c 'grep -qx "restorecon -R $1/federation-hub.service" "$3" && grep -qx "restorecon -R $2/mongodb-org-8.0.repo" "$3"' _ "$SYSTEMD_DIR" "$YUM_REPOS_DIR" "$L/selinux"
  : > "$L/selinux"
  run_fh; expect_rc 0 "re-run"; check "  ... no second rule" bash -c '! grep -q "semanage.*mongod_var_lib_t" "$1"' _ "$L/selinux"
  rm "$ST/fc-rule"; touch "$ST/no-semanage"; : > "$L/selinux"
  run_fh; expect_rc 0 "no semanage: warns, carries on"
  check "  ... says so" has "could not add a rule labelling"
  check "  ... and does not restorecon the folder (would undo configure.sh's chcon)" bash -c '! grep -qx "restorecon -R $1" "$2"' _ "$FEDHUB_MONGO_DATA" "$L/selinux"
}

test_rpm_no_avx() {
  set_rocky; set_cpu no-avx; use_podman
  rpm_install; expect_rc 0 "no AVX, rpm hub: installs"
  local b=$FEDHUB_ROOT/configs/federation-hub-broker.yml
  check "  ... no mongodb-org, no MongoDB repository" bash -c '! grep -q mongodb-org "$1" && [ ! -e "$2/mongodb-org-8.0.repo" ]' _ "$L/dnf" "$YUM_REPOS_DIR"
  check "  ... MongoDB 4.4 in podman on 127.0.0.1" grep -q -- "--network host --name fedhub-mongodb .*mongod --auth --quiet --bind_ip 127.0.0.1 --port 27117" "$L/podman"
  check "  ... the hub pointed at it" test "$(yget "$b" dbHost):$(yget "$b" dbPort)" = 127.0.0.1:27117
  check "  ... the unit waits for it" grep -q "^Wants=fedhub-mongodb.service" "$SYSTEMD_DIR/federation-hub.service"
}

test_rpm_old_database() {
  set_rocky
  mkdir -p "$FEDHUB_MONGO_DATA"; touch "$FEDHUB_MONGO_DATA/WiredTiger"; echo 7.0 > "$FEDHUB_MONGO_DATA/.c4raven-mongodb-version"
  mkdir -p "$YUM_REPOS_DIR"
  printf '[mongodb-org-6.0]\nname=MongoDB Repository\nbaseurl=https://repo.mongodb.org/yum/redhat/$releasever/mongodb-org/6.0/x86_64/\ngpgcheck=1\nenabled=1\n' > "$YUM_REPOS_DIR/mongodb-org.repo"
  rpm_install; expect_rc 1 "database from 7.0 and TAK's 6.0 repo file in yum.repos.d: stops"
  check "  ... names the other repository" has "$YUM_REPOS_DIR/mongodb-org.repo is another MongoDB repository"
  check "  ... nothing installed" bash -c '! grep -qs "mongodb-org$" "$1"' _ "$L/dnf"
  sed -i 's/^enabled=1/enabled=0/' "$YUM_REPOS_DIR/mongodb-org.repo"
  rpm_install; expect_rc 0 "that repo disabled: installs"
  check "  ... MongoDB 7.0, the database's, from redhat/9" grep -qx 'baseurl=https://repo.mongodb.org/yum/redhat/9/mongodb-org/7.0/x86_64/' "$YUM_REPOS_DIR/mongodb-org-7.0.repo"
  check "  ... checked for redhat/9 7.0 on repo.mongodb.org" grep -q "repo.mongodb.org/yum/redhat/9/mongodb-org/7.0/x86_64/repodata/repomd.xml" "$L/calls"
}

test_rpm_on_docker_hub() {
  # A Docker-release hub on Rocky keeps working; an rpm doesn't replace it.
  set_rocky; use_podman
  docker_install "$V2"; expect_rc 0 "Docker release on Rocky"
  make_rpm "$HOME/Downloads" "$RPMV" >/dev/null
  run_fh; expect_rc 0 "re-run with an rpm in Downloads: the docker hub, untouched"
  check "  ... no dnf install of the rpm" bash -c '! grep -qs "\.rpm" "$1"' _ "$L/dnf"
  run_fh --check; check "  ... --check: docker" has "installed (docker $V2)"
  rpm_install; expect_rc 1 "--artifact rpm over a docker hub: refused"
  check "  ... names the docker install" has "already installed here as the docker release"
}

test_rpm_offline_preinstalled() {
  # The Federation Hub bundle's install-el9.sh installs MongoDB, mongosh, Java
  # and the rpm from its own folder first; install-fedhub.sh then needs no
  # network and no dnf.
  set_rocky; touch "$ST/no-java"; echo 8.0 > "$ST/mongod-version"
  RPM=$(make_rpm "$T/rel dir" "$RPMV")
  dnf install -y -q mongodb-org mongodb-mongosh java-17-openjdk-headless "$RPM"
  : > "$L/dnf"; : > "$L/calls"
  export RAVEN_OFFLINE_INSTALL=1
  run_fh --artifact "$RPM" --host fh.example.test; expect_rc 0 "offline, everything installed by the bundle"
  check "  ... no dnf" test ! -s "$L/dnf"
  check "  ... no curl (no key, no repository probe)" bash -c '! grep -q "^curl" "$1"' _ "$L/calls"
  check "  ... no MongoDB repository or key written" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ] && [ -z "$(ls -A "$2" 2>/dev/null)" ]' _ "$YUM_REPOS_DIR" "$T/rpm-gpg"
  check "  ... hub started" test -e "$ST/active/federation-hub"
}

test_rpm_offline_no_mongod() {
  set_rocky
  export RAVEN_OFFLINE_INSTALL=1
  rpm_install; expect_rc 1 "offline, MongoDB not installed: stops"
  check "  ... points at the bundle's install-el9.sh" has "install-el9.sh"
  check "  ... no curl, no repository, no key" bash -c '! grep -qs "^curl" "$1" && [ -z "$(ls -A "$2" 2>/dev/null)" ] && [ -z "$(ls -A "$3" 2>/dev/null)" ]' _ "$L/calls" "$YUM_REPOS_DIR" "$T/rpm-gpg"
}

test_rpm_offline_no_avx() {
  # No AVX: install-el9.sh installs podman (not MongoDB); 4.4 comes from images/.
  set_rocky; set_cpu no-avx; use_podman
  RPM=$(make_rpm "$T/rel dir" "$RPMV")
  dnf install -y -q mongodb-mongosh java-17-openjdk-headless "$RPM"
  : > "$L/dnf"; : > "$L/calls"
  export RAVEN_OFFLINE_INSTALL=1 RAVEN_FEDHUB_IMAGES=$T/images; mkdir -p "$T/images"
  touch "$T/images/docker.io_library_mongo_4.4.tar"
  run_fh --artifact "$RPM" --host fh.example.test; expect_rc 0 "offline, no AVX: MongoDB 4.4 from the bundle's image"
  check "  ... loaded, not pulled" bash -c 'grep -q "^podman load" "$1" && ! grep -q "^podman pull" "$1"' _ "$L/podman"
  check "  ... no dnf, no curl" bash -c '[ ! -s "$1" ] && ! grep -q "^curl" "$2"' _ "$L/dnf" "$L/calls"
}

t docker_other_version   test_docker_other_version_refused
t docker_upgrade         test_docker_upgrade_carries_state
t docker_reinstall       test_docker_reinstall_reuses_db_password
t docker_unknown_db_pw   test_docker_unknown_db_password
t docker_fresh_pw        test_docker_fresh_random_password
t docker_port_first      test_docker_port_check_first
t docker_certs_offline   test_docker_certs_when_hub_exits
t docker_check_running   test_docker_check_needs_running
t docker_snap            test_docker_snap
t docker_no_avx          test_docker_no_avx
t docker_no_avx_offline  test_docker_no_avx_offline
t docker_lost_avx        test_docker_lost_avx
t podman_e2e             test_podman_e2e
t podman_emulation       test_podman_docker_emulation
t podman_offline         test_podman_offline_images
t docker_offline         test_docker_offline_images
t podman_no_avx          test_podman_no_avx
t engine_choice          test_engine_choice
t engine_docker_stopped  test_docker_stopped_keeps_engine
t engine_asked_podman    test_docker_hub_asked_for_podman
t deb_no_avx             test_deb_no_avx
t deb_lost_avx           test_deb_lost_avx
t deb_no_avx_mongod      test_deb_no_avx_running_mongod
t deb_no_avx_password    test_deb_no_avx_wrong_password
t deb_trixie_java        test_deb_trixie_no_java17
t deb_debian_arm64       test_deb_debian_arm64
t deb_ubuntu_arm64       test_deb_ubuntu_arm64
t deb_mongo_login        test_deb_mongo_login
t deb_mongo_login_fails  test_deb_mongo_login_fails
t deb_mongosh_required   test_deb_mongosh_required
t deb_generator_unit     test_deb_generator_unit
t deb_mongod_enabled     test_deb_mongod_enabled
t deb_dead_hub           test_deb_dead_hub_restarted
t deb_old_unit           test_deb_old_unit_upgraded
t deb_custom_unit        test_deb_custom_unit_kept
t repair_unit_no_deb     test_repair_unit_needs_deb
t rpm_e2e                test_rpm_e2e
t rpm_aarch64            test_rpm_aarch64
t rpm_ppc64le            test_rpm_ppc64le
t rpm_bad_key            test_rpm_bad_key
t rpm_upgrade            test_rpm_upgrade
t rpm_not_fedhub         test_rpm_not_fedhub
t rpm_repair_unit        test_rpm_repair_unit
t rpm_selinux            test_rpm_selinux
t rpm_no_avx             test_rpm_no_avx
t rpm_old_database       test_rpm_old_database
t rpm_on_docker_hub      test_rpm_on_docker_hub
t rpm_offline            test_rpm_offline_preinstalled
t rpm_offline_no_mongod  test_rpm_offline_no_mongod
t rpm_offline_no_avx     test_rpm_offline_no_avx

echo
pass=$(grep -c '^PASS' "$RESULTS"); fail=$(grep -c '^FAIL' "$RESULTS")
echo "$pass passed, $fail failed"
grep '^FAIL' "$RESULTS" | sed 's/^FAIL /  - /'
rm -f "$RESULTS"
[ "$fail" = 0 ]
