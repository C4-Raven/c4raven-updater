# Federation Hub from TAK.gov's takserver-fed-hub_<ver>_all.deb (Debian and
# Ubuntu): MongoDB, Java, the package, Mongo auth, the systemd unit, and the
# UI port fix. The generalised form of ~/federation-hub-setup/0[1-4]-*.sh.
# The .rpm (lib/fedhub_rpm.sh) installs the same files, so everything here
# that is not about apt/dpkg serves it too: MongoDB's version and login, the
# kernel and CPU checks, the unit, the UI port fix, authorising the admin and
# starting the hub.
# Sourced by install-fedhub.sh after lib/common.sh and lib/fedhub.sh.
# shellcheck shell=bash
# shellcheck disable=SC2034,SC2015  # FH_* state is shared with fedhub.sh; A && B || die is intended

# Installed version of the package, empty when it isn't installed.
fh_deb_installed_version() {
  command -v dpkg-query >/dev/null 2>&1 || return 0
  local s
  s=$(dpkg-query -W -f='${Status}|${Version}' "$FEDHUB_PKG" 2>/dev/null || true)
  case "$s" in "install ok installed|"*) printf '%s' "${s#*|}" ;; esac
}

# fh_mongo_repo -> "VERSION<TAB>apt source suite and components" for this
# release. MongoDB publishes 7.0 for jammy and bookworm, and only 8.0 for
# noble; newer or unknown Ubuntu releases get noble's packages, unknown
# Debian releases bookworm's.
# On Rocky/Alma/RHEL the same shape names MongoDB's yum repository:
# "8.0<TAB>redhat 9/mongodb-org/8.0 x86_64" is
# https://repo.mongodb.org/yum/redhat/9/mongodb-org/8.0/x86_64/. 8.0 is
# published for RHEL 8 and 9, x86_64 and aarch64; other releases get 9's.
# shellcheck disable=SC1090  # OS_RELEASE is a path chosen at run time
fh_mongo_repo() {
  local id codename like ubuntu_cn vid
  id=$(. "$OS_RELEASE" 2>/dev/null; printf '%s' "${ID:-}")
  like=$(. "$OS_RELEASE" 2>/dev/null; printf '%s' "${ID_LIKE:-}")
  codename=$(. "$OS_RELEASE" 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
  ubuntu_cn=$(. "$OS_RELEASE" 2>/dev/null; printf '%s' "${UBUNTU_CODENAME:-}")
  if case " $id $like " in *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*) true ;; *) false ;; esac; then
    vid=$(. "$OS_RELEASE" 2>/dev/null; printf '%s' "${VERSION_ID:-}")
    case "${vid%%.*}" in 8) vid=8 ;; *) vid=9 ;; esac
    printf '8.0\tredhat %s/mongodb-org/8.0 %s' "$vid" "$(fh_rpm_arch)"
  elif [ "$id" = ubuntu ] || { [ "$id" != debian ] && [ -n "$ubuntu_cn" ]; } || case " $like " in *" ubuntu "*) true ;; *) false ;; esac; then
    [ "$id" = ubuntu ] || codename=${ubuntu_cn:-$codename}
    case "$codename" in
      jammy) printf '7.0\tubuntu jammy/mongodb-org/7.0 multiverse' ;;
      focal) printf '7.0\tubuntu focal/mongodb-org/7.0 multiverse' ;;
      *)     printf '8.0\tubuntu noble/mongodb-org/8.0 multiverse' ;;
    esac
  else
    printf '7.0\tdebian bookworm/mongodb-org/7.0 main'
  fi
}

fh_java_major() {
  local v
  v=$(java -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\)\(\.[0-9]*\)*.*".*/\1/p' | head -n 1)
  [ "$v" = 1 ] && v=8   # "1.8.0_x"
  printf '%s' "${v:-0}"
}

FEDHUB_MONGOSH_BIN="${FEDHUB_MONGOSH_BIN:-mongosh}"
FEDHUB_MONGO_WAIT_SECS="${FEDHUB_MONGO_WAIT_SECS:-60}"

# rpm's name for the same architecture (x86_64, aarch64, ...).
fh_rpm_arch() {
  case "$(fh_deb_arch)" in amd64) echo x86_64 ;; arm64) echo aarch64 ;; *) fh_deb_arch ;; esac
}

# dpkg's architecture name (amd64, arm64, ...); FEDHUB_ARCH overrides it.
fh_deb_arch() {
  local a=${FEDHUB_ARCH:-}
  [ -n "$a" ] || a=$(dpkg --print-architecture 2>/dev/null || true)
  [ -n "$a" ] || a=$(uname -m)
  case "$a" in x86_64) a=amd64 ;; aarch64) a=arm64 ;; esac
  printf '%s' "$a"
}

# What MongoDB's CPU requirement is on this architecture, for error messages.
fh_mongo_cpu_note() {
  case "$(fh_deb_arch)" in
    arm64) printf 'On ARM, MongoDB 5+ needs an ARMv8.2-A CPU or newer (Raspberry Pi 5, AWS Graviton2+, Ampere Altra; not a Raspberry Pi 4).' ;;
    *)     printf 'On x86, MongoDB 5+ needs a CPU with AVX (in a VM: a CPU type that passes AVX through, e.g. Proxmox "host").' ;;
  esac
}

# Can MongoDB's apt (or yum) repository serve this machine? Its Debian
# packages are amd64-only; its Ubuntu and RHEL ones are amd64 and arm64.
fh_deb_mongo_arch_ok() {
  local repo suite arch
  repo=$(fh_mongo_repo); suite=${repo#*$'\t'}; arch=$(fh_deb_arch)
  case "$suite:$arch" in
    debian*:amd64|ubuntu*:amd64|ubuntu*:arm64|redhat*:amd64|redhat*:arm64) return 0 ;;
    redhat*:*)
      die "MongoDB publishes its Rocky/Alma/RHEL packages for x86_64 and aarch64 only; this machine is $(fh_rpm_arch), so the .rpm install has no database to use here." ;;
    debian*:*)
      die "MongoDB publishes its Debian packages for amd64 only, and this is $arch Debian, so the .deb install has no database to use here. Use an amd64 machine, or Ubuntu 22.04/24.04 on arm64 (MongoDB's Ubuntu packages include arm64; $(FEDHUB_ARCH=arm64 fh_mongo_cpu_note))." ;;
    *)
      die "MongoDB publishes packages for amd64 and arm64 only; this machine is $arch, so the package install has no database to use here." ;;
  esac
}

# fh_apt_has PKG -- apt can install PKG (it has a candidate version).
fh_apt_has() {
  local c
  c=$(apt-cache policy "$1" 2>/dev/null | sed -n 's/^ *Candidate: *//p' | head -n 1)
  [ -n "$c" ] && [ "$c" != "(none)" ]
}

# fh_deb_java_dep_ok DEB -- the package Depends on a specific JDK
# (openjdk-17-jdk for 5.x). Debian 13 has no Java 17, so apt would fail on it
# only after MongoDB had been set up; check first. Only the openjdk-*
# alternatives are checked (virtual packages have no candidate of their own).
fh_deb_java_dep_ok() {
  local abs=$1 deps group alt name found need updated=0
  deps=$(dpkg-deb -f "$abs" Depends 2>/dev/null || true)
  [ -n "$deps" ] || return 0
  local IFS=','
  for group in $deps; do
    case "$group" in *openjdk-*) ;; *) continue ;; esac
    found=0; need=""
    IFS='|'
    for alt in $group; do
      name=$(sed -E 's/\(.*\)//; s/:[a-z0-9]+//; s/[[:space:]]//g' <<< "$alt")
      [ -n "$name" ] || continue
      need="${need:+$need or }$name"
      fh_apt_has "$name" && { found=1; break; }
    done
    if [ "$found" = 0 ] && [ "$updated" = 0 ]; then
      # Lists may just be stale (a fresh machine): refresh once and look again.
      updated=1
      retry as_root env DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null 2>&1 || true
      for alt in $group; do
        name=$(sed -E 's/\(.*\)//; s/:[a-z0-9]+//; s/[[:space:]]//g' <<< "$alt")
        [ -n "$name" ] && fh_apt_has "$name" && { found=1; break; }
      done
    fi
    IFS=','
    [ "$found" = 1 ] && continue
    die "$abs depends on $need, which this system's apt sources don't offer (Debian 13 \"trixie\" has no Java 17, only 21 and newer), so the package can't be installed here. Use the Federation Hub Docker release instead: download takserver-fed-hub-docker-<version>.zip from tak.gov and run: $FH_SELF --artifact /path/to/that.zip"
  done
  return 0
}

# ---- MongoDB 8 and the kernel / CPU ------------------------------------------------
# MongoDB 8.x refuses to start on Linux 6.19.0 through 7.0.13 ("MongoDB cannot
# start: Linux kernel versions 6.19.0 through 7.0.13 have a known
# incompatibility", SERVER-121912): those kernels break TCMalloc's use of
# rseq. Ubuntu 26.04's kernels report 7.0.0-N in `uname -r` whatever upstream
# release they carry, so they trip it too. Starting mongod with
# GLIBC_TUNABLES=glibc.pthread.rseq=1 leaves rseq to glibc, and mongod starts
# (TCMalloc falls back from its per-CPU caches; no difference for the hub's
# small database). Confirmed on Ubuntu 26.04 with MongoDB 8.0.38, 2026-11-27.
# Tests: FH_KERNEL_RELEASE, FH_VERSION_SIGNATURE and FH_CPUINFO stand in for
# uname -r, /proc/version_signature and /proc/cpuinfo.
FH_MONGOD_DROPIN_NAME=raven-kernel-rseq.conf

# fh_kver_affected VERSION -- 0 if VERSION (7.0.0-15-generic, 7.0.14, ...) is
# in 6.19.0..7.0.13.
fh_kver_affected() {
  local v=${1%%[-+~ ]*} maj min pat n
  IFS=. read -r maj min pat _ <<< "$v"
  case "$maj$min" in ''|*[!0-9]*) return 1 ;; esac
  pat=${pat:-0}; pat=${pat%%[!0-9]*}; pat=${pat:-0}
  n=$(( maj * 1000000 + min * 1000 + pat ))
  [ "$n" -ge 6019000 ] && [ "$n" -le 7000013 ]
}

# fh_mongo_kernel_affected -- 0 if MongoDB 8's kernel check would stop
# mongod here: by uname -r, or by the upstream release Ubuntu records in
# /proc/version_signature.
fh_mongo_kernel_affected() {
  local rel sig
  rel=${FH_KERNEL_RELEASE:-$(uname -r 2>/dev/null || true)}
  fh_kver_affected "$rel" && return 0
  sig=$(awk '{ print $NF }' "${FH_VERSION_SIGNATURE:-/proc/version_signature}" 2>/dev/null || true)
  [ -n "$sig" ] && fh_kver_affected "$sig"
}

# fh_deb_mongo_kernel_dropin -- on an affected kernel, a systemd drop-in that
# starts mongod with glibc owning rseq; mongod is restarted when the drop-in
# is new and it is running. Nothing on other kernels.
fh_deb_mongo_kernel_dropin() {
  local d="$SYSTEMD_DIR/mongod.service.d"
  fh_mongo_kernel_affected || return 0
  if printf '%s\n' \
      "# Written by c4raven-updater's install-fedhub.sh. MongoDB 8 refuses to start on" \
      "# Linux 6.19.0-7.0.13 (and Ubuntu's 7.0.0-N kernels), SERVER-121912; letting" \
      "# glibc own rseq lets it start. Remove once the kernel is 7.0.14+ upstream and" \
      "# reports it in uname -r." \
      "[Service]" \
      "Environment=GLIBC_TUNABLES=glibc.pthread.rseq=1" \
      | fh_install_file 644 "$FH_ROOT_OWNER" "$d/$FH_MONGOD_DROPIN_NAME"; then
    fixed "mongod starts with GLIBC_TUNABLES=glibc.pthread.rseq=1 (this kernel trips MongoDB 8's 6.19-7.0.13 check)"
    if [ "$HAS_SYSTEMD" = 1 ]; then
      as_root systemctl daemon-reload
      if unit_active mongod || as_root systemctl is-failed --quiet mongod 2>/dev/null; then
        as_root systemctl reset-failed mongod 2>/dev/null || true
        as_root systemctl restart mongod 2>/dev/null || true
      fi
    fi
  else
    ok "mongod drop-in for this kernel present"
  fi
}

# fh_cpu_lacks_avx -- 0 if this is x86 and the CPU (as the OS sees it) has no
# AVX, which MongoDB 5+ needs; it then dies at start with an illegal
# instruction. Unknown (no /proc/cpuinfo, other arch) counts as fine.
fh_cpu_lacks_avx() {
  local f=${FH_CPUINFO:-/proc/cpuinfo}
  [ "$(fh_deb_arch)" = amd64 ] || return 1
  [ -r "$f" ] || return 1
  grep -qE '^flags[[:space:]]*:' "$f" || return 1
  ! grep -qw avx "$f"
}

# fh_deb_preflight [DEB] -- what would make the install fail halfway, before
# anything is installed.
fh_deb_preflight() {
  local deb=${1:-} abs
  FH_MONGO44=0
  if fh_mongo44_wanted; then FH_MONGO44=1
  else command -v "$FEDHUB_MONGOD_BIN" >/dev/null 2>&1 || { fh_deb_mongo_arch_ok; fh_deb_mongo_version_guard; }; fi
  [ -n "$deb" ] || return 0
  abs=$(readlink -f "$deb")
  [ "$(dpkg-deb -f "$abs" Version 2>/dev/null || true)" = "$(fh_deb_installed_version)" ] && return 0
  fh_deb_java_dep_ok "$abs"
}

# ---- MongoDB's version and an existing database -------------------------------------
# MongoDB opens a database only from its own major version or the one before,
# and only once that one's featureCompatibilityVersion was raised. So when
# mongod is missing (its package was removed) but its database folder is
# still there, a reinstall must bring the MongoDB that made the folder, not
# the newest this OS gets: fh_deb_mongo_version_guard picks that version, or
# stops before anything is changed. FH_MONGO_REPO (fh_mongo_repo's format)
# and FH_MONGO_KEEP (the version the database needs) carry the choice to
# fh_deb_mongod.
FH_MONGO_REPO=""
FH_MONGO_KEEP=""
FEDHUB_MONGO_REPO_URL="${FEDHUB_MONGO_REPO_URL:-https://repo.mongodb.org/apt}"
FEDHUB_MONGO_YUM_URL="${FEDHUB_MONGO_YUM_URL:-https://repo.mongodb.org/yum}"

# fh_deb_mongod_log -- mongod's log file (systemLog.path in MONGOD_CONF).
fh_deb_mongod_log() {
  local l
  l=$(as_root sed -nE 's/^[[:space:]]+path:[[:space:]]*["'\'']?([^"'\''[:space:]]+).*/\1/p' "$MONGOD_CONF" 2>/dev/null | head -n 1 || true)
  printf '%s' "${l:-${FEDHUB_MONGOD_LOG:-/var/log/mongodb/mongod.log}}"
}

# fh_mongo_repo_for VERSION -> fh_mongo_repo's line, for that MongoDB version.
fh_mongo_repo_for() {
  local repo ver suite
  repo=$(fh_mongo_repo); ver=${repo%%$'\t'*}; suite=${repo#*$'\t'}
  printf '%s\t%s' "$1" "${suite/\/mongodb-org\/$ver /\/mongodb-org\/$1 }"
}

# fh_mongo_repo_published LINE -- 0 if MongoDB's apt (or yum) repository has
# that suite.
fh_mongo_repo_published() {
  local suite=${1#*$'\t'} dist path
  dist=${suite%% *}; path=${suite#* }; path=${path%% *}
  if [ "$dist" = redhat ]; then
    curl -fsSL -o /dev/null --max-time 30 "$FEDHUB_MONGO_YUM_URL/redhat/$path/${suite##* }/repodata/repomd.xml" 2>/dev/null
    return
  fi
  curl -fsSL -o /dev/null --max-time 30 "$FEDHUB_MONGO_REPO_URL/$dist/dists/$path/Release" 2>/dev/null
}

# fh_mongo_next_major VERSION -> the MongoDB major release after VERSION
# (4.4 -> 5.0, 7.0 -> 8.0), the one that opens its databases.
fh_mongo_next_major() {
  case "$1" in
    4.4) echo 5.0 ;;
    [0-9]*.0) echo "$(( ${1%%.*} + 1 )).0" ;;
  esac
}

fh_deb_mongo_version_guard() {
  local dir have new repo
  FH_MONGO_REPO="" FH_MONGO_KEEP=""
  dir=$(fh_old_db_dir)
  as_root test -e "$dir/WiredTiger" || return 0
  repo=$(fh_mongo_repo); new=${repo%%$'\t'*}
  have=$(fh_db_dir_version "$dir" "$(fh_deb_mongod_log)")
  if [ -z "$have" ]; then
    # As before 2.5.25: install what this system gets. mongod refuses a
    # database it can't open and changes nothing in it.
    warn "$dir holds a database, and nothing says which MongoDB made it; installing MongoDB $new, what this system gets. It opens a database from MongoDB $new or the version before it; if mongod won't start, the database is from another version (write it, for example 7.0, to $dir/$FH_DB_NOTE and re-run) and is left as it was."
    return 0
  fi
  FH_MONGO_KEEP=$have
  if [ "$have" = "$new" ]; then
    ok "MongoDB: the database in $dir is from MongoDB $have, which this system gets"
    return 0
  fi
  repo=$(fh_mongo_repo_for "$have")
  if [[ "$have" =~ ^[0-9]+\.0$ ]] && fh_mongo_repo_published "$repo"; then
    FH_MONGO_REPO=$repo
    ok "MongoDB: the database in $dir is from MongoDB $have, so MongoDB $have is installed, not $new"
    return 0
  fi
  # No $have packages for this system (MongoDB publishes only 8.0 for noble),
  # but $new is the next major version: it opens the database as it is.
  if [ "$(fh_mongo_next_major "$have")" = "$new" ]; then
    FH_MONGO_KEEP=$new
    ok "MongoDB: the database in $dir is from MongoDB $have; MongoDB publishes no $have packages for this system, so MongoDB $new (the next major version, which opens it) is installed"
    warn "MongoDB $new opens the MongoDB $have database with featureCompatibilityVersion $have. Once the hub works, raise it so the next upgrade can open it too: mongosh --eval 'db.adminCommand({setFeatureCompatibilityVersion: \"$new\", confirm: true})' (as the database admin). If mongod won't start, its featureCompatibilityVersion is older than $have: the data is left as it was."
    return 0
  fi
  die "MongoDB is not installed, but $dir holds a database made by MongoDB $have, and MongoDB publishes no $have packages for this system (it would get $new, which can't open it), so nothing was changed. Install MongoDB $have yourself and re-run, or move to MongoDB $new on a machine that still has $have (one major version at a time). To start with an empty database instead (Federation Hub only keeps the last few days of mission updates there), move that folder aside (sudo mv $dir $dir.old), create an empty one owned by MongoDB's user (mongodb; mongod on Rocky/Alma/RHEL), and re-run."
}

# fh_deb_mongod_up -- 0 if mongod is running and answers a ping. Right after
# it was started (FH_MONGOD_STARTED=1) it is given FEDHUB_MONGO_SETTLE_SECS
# first: mongod.service is Type=simple, so `systemctl enable --now` succeeds
# even when mongod then refuses the database and exits.
FH_MONGOD_STARTED=0
FEDHUB_MONGO_SETTLE_SECS="${FEDHUB_MONGO_SETTLE_SECS:-5}"
fh_deb_mongod_up() {
  local port
  [ "$FH_MONGOD_STARTED" = 1 ] && sleep "$FEDHUB_MONGO_SETTLE_SECS"
  if [ "$HAS_SYSTEMD" = 1 ]; then unit_active mongod || return 1; fi
  port=$(as_root sed -nE 's/^[[:space:]]+port:[[:space:]]*([0-9]+).*/\1/p' "$MONGOD_CONF" 2>/dev/null | head -n 1 || true)
  port=${port:-27017}
  if command -v "$FEDHUB_MONGOSH_BIN" >/dev/null 2>&1; then
    timeout 30 "$FEDHUB_MONGOSH_BIN" --quiet --norc "mongodb://127.0.0.1:$port/admin?serverSelectionTimeoutMS=5000" \
      --eval 'quit(db.adminCommand({ping: 1}).ok === 1 ? 0 : 1)' </dev/null >/dev/null 2>&1
  else
    timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$port" 2>/dev/null
  fi
}

# fh_deb_db_note -- note the running mongod's version in its database folder
# (fh_db_dir_version reads it when nothing else tells), once mongod has
# opened it: a mongod that refused the folder must not leave its version
# there, or the next run would take it for the database's.
fh_deb_db_note() {
  local dir v t
  dir=$(fh_old_db_dir)
  as_root test -e "$dir/WiredTiger" || return 0
  v=$("$FEDHUB_MONGOD_BIN" --version 2>/dev/null | sed -nE 's/^db version v([0-9]+\.[0-9]+).*/\1/p' | head -n 1 || true)
  [ -n "$v" ] || return 0
  if ! fh_deb_mongod_up; then
    warn "mongod (MongoDB $v) is not running or does not answer on its port, so $dir is not marked as MongoDB $v's. If it refused the database, sudo journalctl -u mongod -n 50 says why (often a database from another MongoDB version)."
    return 0
  fi
  [ "$(as_root cat "$dir/$FH_DB_NOTE" 2>/dev/null || true)" = "$v" ] && return 0
  t=$(mktemp)
  printf '%s\n' "$v" > "$t"
  as_root install -m 644 "$t" "$dir/$FH_DB_NOTE" 2>/dev/null || true
  rm -f "$t"
}

fh_deb_prereqs() {
  log "MongoDB and Java"
  if [ "$FH_MONGO44" = 1 ]; then
    fh_mongo44_notice "$(fh_old_db_dir)"
    fh_engine
  else
    fh_deb_mongod
  fi
  if [ "$(fh_java_major)" -ge 17 ] 2>/dev/null; then
    ok "Java $(fh_java_major) present"
  else
    # Debian 13 has no 17; 21 runs Federation Hub too.
    pkg_install openjdk-17-jre-headless || pkg_install openjdk-21-jre-headless || die "could not install Java 17+ (openjdk-17-jre-headless)"
    fixed "installed Java $(fh_java_major)"
  fi
}

# The fingerprints of MongoDB's release signing keys (pgp.mongodb.com/server-X.asc;
# each signs that version's apt Release files, checked 2026-12-05).
fh_mongo_key_fpr() {
  case "$1" in
    6.0) echo 39BD841E4BE5FB195A65400E6A26B1AE64C3C388 ;;
    7.0) echo E58830201F7DD82CD808AA84160D26BB1785BA38 ;;
    8.0) echo 4B0752C1BCA238C0B4EE14DC41DE058A4E7DCA05 ;;
  esac
}
# fh_mongo_key_check VERSION FILE -- 0 if FILE holds exactly one key and it is
# that version's pinned one. A second key appended to the file would be
# trusted along with it, and a version with no pinned fingerprint has nothing
# to check against: both are refused. FH_KEY_FPR: the primary key
# fingerprint(s) FILE holds, space-separated.
FH_KEY_FPR=""
fh_mongo_key_check() {
  local want h
  want=$(fh_mongo_key_fpr "$1")
  h=$(mktemp -d)
  FH_KEY_FPR=$(gpg --homedir "$h" --batch --show-keys --with-colons "$2" 2>/dev/null \
    | awk -F: '$1 == "pub" {want = 1; next} $1 == "sub" {want = 0} $1 == "fpr" && want {print $10; want = 0}' \
    | tr '\n' ' ' || true)
  FH_KEY_FPR=${FH_KEY_FPR% }
  rm -rf "$h"
  [ -n "$want" ] && [ "$FH_KEY_FPR" = "$want" ]
}

# fh_apt_source_is_mongo FILE -- 0 if the apt source FILE (.list or deb822
# .sources) has an entry apt uses that is a MongoDB repository: one pointing
# at repo.mongodb.org, or any entry in a file named mongodb-org-*. Commented
# lines and deb822 stanzas with "Enabled: no" do not count.
fh_apt_source_is_mongo() {
  as_root cat "$1" 2>/dev/null | python3 -I -c '
import re, sys
name = sys.argv[1].rsplit("/", 1)[-1]
by_name = name.startswith("mongodb-org-")
text = sys.stdin.read()
def mongo(s):
    return by_name or "repo.mongodb.org" in s
if name.endswith(".list"):
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if re.match(r"deb(-src)?\s", line) and mongo(line):
            sys.exit(0)
    sys.exit(1)
for stanza in re.split(r"\n[ \t]*\n", text):
    fields, key = {}, None
    for line in stanza.splitlines():
        if line.lstrip().startswith("#") or not line.strip():
            continue
        if line[0] in " \t" and key:
            fields[key] += " " + line.strip()
            continue
        k, sep, v = line.partition(":")
        if sep:
            key = k.strip().lower(); fields[key] = v.strip()
    if not fields.get("uris") or fields.get("enabled", "yes").lower() in ("no", "false", "0"):
        continue
    if mongo(fields["uris"]):
        sys.exit(0)
sys.exit(1)
' "$1"
}

fh_deb_mongod() {
  local repo ver suite key list tmp f got
  if command -v "$FEDHUB_MONGOD_BIN" >/dev/null 2>&1; then
    ok "mongod present"
  else
    repo=${FH_MONGO_REPO:-$(fh_mongo_repo)}; ver=${repo%%$'\t'*}; suite=${repo#*$'\t'}
    key="$KEYRING_DIR/mongodb-server-$ver.gpg"
    list="$APT_SOURCES_DIR/mongodb-org-$ver.list"
    # The database needs this version: another MongoDB apt source (left by
    # the removed package) would make apt install its newer one instead.
    # One-line (.list) and deb822 (.sources) files alike, under any name;
    # only entries apt uses (not commented out, not Enabled: no).
    if [ -n "$FH_MONGO_KEEP" ]; then
      for f in "$APT_SOURCES_DIR"/*.list "$APT_SOURCES_DIR"/*.sources; do
        [ -e "$f" ] && [ "$f" != "$list" ] || continue
        fh_apt_source_is_mongo "$f" || continue
        die "the database needs MongoDB $FH_MONGO_KEEP, but $f is another MongoDB apt source, and apt would install that version instead. Remove it (sudo rm $f) and re-run. Nothing was installed."
      done
    fi
    pkg_install curl gnupg ca-certificates || die "could not install curl/gnupg"
    if ! as_root test -s "$key"; then
      tmp=$(mktemp)
      retry curl -fsSL "https://pgp.mongodb.com/server-$ver.asc" -o "$tmp" || { rm -f "$tmp"; die "could not download MongoDB's signing key (network?)"; }
      if ! fh_mongo_key_check "$ver" "$tmp"; then
        rm -f "$tmp"
        [ -n "$(fh_mongo_key_fpr "$ver")" ] \
          || die "there is no pinned fingerprint for MongoDB $ver's signing key here, so it can't be checked; nothing was installed. Install MongoDB $ver yourself (https://www.mongodb.com/docs/manual/installation/) and re-run."
        die "MongoDB's signing key from https://pgp.mongodb.com/server-$ver.asc is not the one expected (it holds ${FH_KEY_FPR:-no readable key}, not exactly $(fh_mongo_key_fpr "$ver")); nothing was installed."
      fi
      as_root mkdir -p "$KEYRING_DIR"
      as_root gpg --dearmor --yes -o "$key" "$tmp" || { rm -f "$tmp"; die "gpg --dearmor of MongoDB's key failed"; }
      as_root chmod 644 "$key"
      rm -f "$tmp"
    fi
    fh_deb_mongo_arch_ok
    printf 'deb [ arch=%s signed-by=%s ] https://repo.mongodb.org/apt/%s\n' "$(fh_deb_arch)" "$key" "$suite" \
      | fh_install_file 644 "$FH_ROOT_OWNER" "$list" && fixed "added the MongoDB $ver apt repository ($suite)"
    pkg_install mongodb-org || die "installing mongodb-org failed (output above). $(fh_mongo_cpu_note)"
    got=$("$FEDHUB_MONGOD_BIN" --version 2>/dev/null | sed -nE 's/^db version v([0-9]+\.[0-9]+).*/\1/p' | head -n 1 || true)
    if [ -n "$FH_MONGO_KEEP" ] && [ -n "$got" ] && [ "$got" != "$FH_MONGO_KEEP" ]; then
      die "apt installed MongoDB $got, but the database in $(fh_old_db_dir) needs MongoDB $FH_MONGO_KEEP; mongod was not started. Remove it (sudo apt-get remove 'mongodb-org*'), check the MongoDB sources in $APT_SOURCES_DIR, and re-run."
    fi
    fixed "installed MongoDB ${got:-$ver}"
  fi
  fh_deb_mongod_start
}

# fh_deb_mongod_start -- the installed mongod running and enabled (both
# packages ship mongod.service), its kernel drop-in, and the database's note.
fh_deb_mongod_start() {
  fh_deb_mongo_kernel_dropin
  if [ "$HAS_SYSTEMD" = 1 ]; then
    if unit_active mongod; then
      # Running but not enabled (started by hand): it, and so the hub, which
      # Requires it, would not come back after a reboot.
      systemctl is-enabled --quiet mongod 2>/dev/null \
        || { as_root systemctl enable mongod >/dev/null 2>&1 && fixed "enabled mongod (start at boot)"; } \
        || warn "could not enable mongod; it won't start at boot (sudo systemctl enable mongod)"
    else
      { as_root systemctl enable --now mongod && FH_MONGOD_STARTED=1 && fixed "started mongod"; } \
        || die "mongod would not start: sudo journalctl -u mongod -n 50. $(fh_mongo_cpu_note)"
    fi
  else
    warn "no systemd: start mongod yourself (mongod --config $MONGOD_CONF)"
  fi
  fh_deb_db_note
}

# fh_deb_package [DEB] -- install DEB unless that version is installed.
fh_deb_package() {
  local deb=${1:-} want have pkg abs
  log "Federation Hub package"
  have=$(fh_deb_installed_version)
  if [ -z "$deb" ]; then
    [ -n "$have" ] || die "the $FEDHUB_PKG package is not installed and no .deb was given (--artifact)."
    ok "$FEDHUB_PKG $have installed"
  else
    abs=$(readlink -f "$deb")
    pkg=$(dpkg-deb -f "$abs" Package 2>/dev/null || true)
    [ "$pkg" = "$FEDHUB_PKG" ] || die "$abs is not the $FEDHUB_PKG package (Package: ${pkg:-unreadable})."
    want=$(dpkg-deb -f "$abs" Version)
    if [ "$have" = "$want" ]; then
      ok "$FEDHUB_PKG $have already installed"
    else
      # One argv word, absolute: apt treats it as a file, spaces and all.
      retry as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$abs" \
        || die "apt-get install of $abs failed (output above)."
      fixed "installed $FEDHUB_PKG $want${have:+ (was $have)}"
      FH_CHANGED=1
    fi
  fi
  FH_VERSION=$(fh_deb_installed_version)
  as_root test -d "$FEDHUB_ROOT/certs" || die "$FEDHUB_ROOT/certs is missing after installing $FEDHUB_PKG."
  id "$FEDHUB_TAK_USER" >/dev/null 2>&1 || die "the package did not create the '$FEDHUB_TAK_USER' user."
}

# MongoDB authentication: the package's own configure.sh creates the database
# user from (or writes) dbUsername/dbPassword in the broker config and turns
# authorization on. It has no `set -e` and ends in an echo, so its exit
# status means nothing: success is that user actually logging in.

# mongosh: configure.sh creates the user with it, and the check below uses it.
fh_deb_mongosh() {
  command -v "$FEDHUB_MONGOSH_BIN" >/dev/null 2>&1 && return 0
  pkg_install mongodb-mongosh || true
  command -v "$FEDHUB_MONGOSH_BIN" >/dev/null 2>&1 \
    || die "mongosh is not installed, and configure.sh needs it to create the database user (it comes with MongoDB's $PKG_MGR repository as mongodb-mongosh): sudo $([ "$PKG_MGR" = apt ] && echo apt-get || echo dnf) install mongodb-mongosh, then re-run."
  fixed "installed mongosh"
}

# fh_deb_mongo_login -- log in to mongod (127.0.0.1, net.port from
# MONGOD_CONF) as dbUsername/dbPassword from the broker config. The
# credentials are read inside the root process and reach mongosh through its
# environment, never a command line. 0 = logged in, 2 = refused, 4 = no
# credentials in the config, other = mongod not answering.
fh_deb_mongo_login() {
  as_root python3 -I - "$FH_BROKER_YML" "$MONGOD_CONF" "$(command -v "$FEDHUB_MONGOSH_BIN")" <<'PY'
import os, re, subprocess, sys
yml, conf, mongosh = sys.argv[1:4]

def get(path, rx):
    try:
        for line in open(path):
            m = re.match(rx, line.rstrip("\r\n"))
            if m:
                v = m.group(1).split(" #")[0].strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                    v = v[1:-1]
                return v
    except OSError:
        pass
    return ""

user = get(yml, r"^dbUsername:(.*)$") or "martiuser"   # setup-db.sh's default
pw = get(yml, r"^dbPassword:(.*)$")
if not pw:
    sys.exit(4)
port = get(conf, r"^\s+port:(.*)$") or "27017"
js = ("try { db.getSiblingDB('admin').auth(process.env.FH_DB_USER, process.env.FH_DB_PASS); quit(0) } "
      "catch (e) { quit(e.code === 18 || e.codeName === 'AuthenticationFailed' ? 2 : 3) }")
env = dict(os.environ, FH_DB_USER=user, FH_DB_PASS=pw)
try:
    r = subprocess.run([mongosh, "--quiet", "--norc", f"mongodb://127.0.0.1:{port}/admin?serverSelectionTimeoutMS=5000",
                        "--eval", js], env=env, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
except (OSError, subprocess.TimeoutExpired):
    sys.exit(3)
sys.exit(r.returncode if r.returncode in (0, 2) else 3)
PY
}

# fh_deb_mongo_wait_login -- fh_deb_mongo_login, waiting up to
# FEDHUB_MONGO_WAIT_SECS for a mongod that is (re)starting to answer.
fh_deb_mongo_wait_login() {
  local i rc
  for ((i = 0; ; i += 2)); do
    rc=0; fh_deb_mongo_login || rc=$?
    case "$rc" in 0|2|4) return "$rc" ;; esac
    [ "$i" -lt "$FEDHUB_MONGO_WAIT_SECS" ] || return "$rc"
    sleep 2
  done
}

# fh_deb_mongo44 -- the database for a CPU without AVX: MongoDB 4.4 in a
# container on the host's own network, so it listens on 127.0.0.1 only and
# depends on no container network or port forwarding.
fh_deb_mongo44() {
  local out c=$FEDHUB_MONGO44_UNIT
  FEDHUB_DOCKER_DB_DIR="$FEDHUB_MONGO44_BASE/db" FEDHUB_DOCKER_DB_CREDS="$FEDHUB_MONGO44_BASE/credentials"
  fh_db_credentials "$c"
  out=$(fh_yml_set "$FH_BROKER_YML" "dbHost=127.0.0.1" "dbPort=$FEDHUB_MONGO44_PORT") || die "could not edit $FH_BROKER_YML"
  [ -n "$out" ] && { FH_CHANGED=1; fixed "federation-hub-broker.yml: set $out (MongoDB 4.4)"; }
  fh_mongo44_run "$c" --network host -- --bind_ip 127.0.0.1 --port "$FEDHUB_MONGO44_PORT"
  fh_mongo44_user "$c" "$FEDHUB_MONGO44_PORT"
  fh_ctr_boot "$FEDHUB_MONGO44_UNIT" "MongoDB 4.4 for TAK Federation Hub" "$c"
}

fh_deb_mongo_auth() {
  local has_pw=0 has_auth=0 rc out
  log "MongoDB authentication"
  if [ "$FH_MONGO44" = 1 ]; then fh_deb_mongo44; return 0; fi
  # Back on the packaged MongoDB (the 4.4 folder was moved away).
  if [ "$(fh_yml_get "$FH_BROKER_YML" dbPort)" = "$FEDHUB_MONGO44_PORT" ]; then
    out=$(fh_yml_set "$FH_BROKER_YML" "dbHost=localhost" "dbPort=27017") || die "could not edit $FH_BROKER_YML"
    FH_CHANGED=1; fixed "federation-hub-broker.yml: set $out (the packaged MongoDB)"
    # Its unit stops the 4.4 container too; the container itself is kept.
    [ "$HAS_SYSTEMD" = 1 ] && { as_root systemctl disable --now "$FEDHUB_MONGO44_UNIT" >/dev/null 2>&1 || true; }
  fi
  fh_deb_mongosh
  as_root grep -qE '^dbPassword:[[:space:]]*["'"'"']?[^"'"'"'[:space:]]' "$FH_BROKER_YML" 2>/dev/null && has_pw=1
  as_root grep -qE '^[[:space:]]*authorization:[[:space:]]*["'"'"']?enabled' "$MONGOD_CONF" 2>/dev/null && has_auth=1
  if [ "$has_pw" = 1 ] && [ "$has_auth" = 1 ]; then
    rc=0; fh_deb_mongo_wait_login || rc=$?
    case "$rc" in
      0) ok "database user logs in; authorization enabled"; return 0 ;;
      2|4) warn "the database user in $FH_BROKER_YML can't log in to MongoDB; running configure.sh again to create it" ;;
      *) die "mongod is not answering on 127.0.0.1 (sudo systemctl status mongod; sudo journalctl -u mongod -n 50)." ;;
    esac
  fi
  [ "$HAS_SYSTEMD" = 1 ] || die "configure.sh needs systemd to restart mongod; this host has none."
  # configure.sh prints the generated create_user.js, password and all: hide it.
  as_root "$FEDHUB_ROOT/scripts/db/configure.sh" 2>&1 | sed -E "s/(pwd: *')[^']*/\1<hidden>/" \
    || die "$FEDHUB_ROOT/scripts/db/configure.sh failed (output above)."
  as_root grep -qE '^dbPassword:[[:space:]]*["'"'"']?[^"'"'"'[:space:]]' "$FH_BROKER_YML" \
    && as_root grep -qE '^[[:space:]]*authorization:[[:space:]]*["'"'"']?enabled' "$MONGOD_CONF" \
    || die "configure.sh ran but the database password / authorization are still not set."
  rc=0; fh_deb_mongo_wait_login || rc=$?
  case "$rc" in
    0) ;;
    2|4) die "configure.sh ran, but the database user in $FH_BROKER_YML still can't log in to MongoDB (output above). If that user already existed with another password, configure.sh can't change it: set dbPassword in $FH_BROKER_YML to that user's password, or drop the user in MongoDB, then re-run." ;;
    *) die "mongod is not answering on 127.0.0.1 after configure.sh restarted it (sudo journalctl -u mongod -n 50)." ;;
  esac
  FH_CHANGED=1
  fixed "MongoDB: database user created and logs in, authorization enabled"
}

# Federation Hub's UI also starts Spring's default web server on 8080 (taken
# by other things, and not needed): move it to 127.0.0.1:9105.
fh_deb_ui_port_fix() {
  local f="$FEDHUB_ROOT/scripts/federation-hub-ui.sh"
  if ! as_root test -f "$f"; then warn "$f not found; the UI port fix was not applied"; return 0; fi
  if as_root grep -q '^export JDK_JAVA_OPTIONS=.*-Dserver\.port=' "$f"; then
    ok "federation-hub-ui.sh already moves the UI's web server to 127.0.0.1:9105"
  elif as_root grep -q '^export JDK_JAVA_OPTIONS=.*-DIGNITE_UPDATE_NOTIFIER=false' "$f"; then
    as_root sed -i '/^export JDK_JAVA_OPTIONS=/s/-DIGNITE_UPDATE_NOTIFIER=false/-DIGNITE_UPDATE_NOTIFIER=false -Dserver.port=9105 -Dserver.address=127.0.0.1/' "$f"
    FH_CHANGED=1; fixed "federation-hub-ui.sh: UI web server moved off 8080 to 127.0.0.1:9105"
  else
    warn "$f has no JDK_JAVA_OPTIONS line with -DIGNITE_UPDATE_NOTIFIER=false (a newer package?); add -Dserver.port=9105 -Dserver.address=127.0.0.1 to it yourself if the UI fails on port 8080"
  fi
}

# A real federation-hub.service: a file in a unit directory, or whatever
# systemd loaded it from -- unless that is systemd-sysv-generator's wrapper
# (/run/systemd/generator*) for the package's /etc/init.d/federation-hub*
# scripts, which makes `systemctl cat` succeed although no unit was written.
fh_deb_real_unit() {
  local d frag
  for d in "$SYSTEMD_DIR" $SYSTEMD_LIB_DIRS; do
    as_root test -f "$d/federation-hub.service" && return 0
  done
  [ "$HAS_SYSTEMD" = 1 ] || return 1
  frag=$(systemctl show -p FragmentPath --value federation-hub.service 2>/dev/null || true)
  case "$frag" in ""|/run/systemd/generator*) return 1 ;; esac
  as_root test -f "$frag"
}

# The package's postinst only registers the service on RHEL (the .rpm's
# writes the unsupervised unit described below, on every install and
# upgrade, and so it is upgraded again each time); write the unit from
# 04-finish-and-start.sh when there is none. Unlike that one, it is
# supervised: bash waits for the FIRST of the four parts to exit (wait -n)
# and then fails, so systemd stops the other three and restarts all four
# (Restart=on-failure); with a plain `wait` plus RemainAfterExit=yes a dead
# hub stayed "active" and a killed one stayed down until started by hand.
# That older unit (the one 04-finish-and-start.sh used to write) is upgraded
# in place, the old file kept beside it; any other existing unit is left alone.

# fh_deb_unit_outdated -- 0 if $SYSTEMD_DIR/federation-hub.service is the old
# unsupervised unit: it runs the four hub scripts but has no Restart= line.
fh_deb_unit_outdated() {
  local u="$SYSTEMD_DIR/federation-hub.service"
  as_root test -f "$u" || return 1
  as_root grep -q 'federation-hub-broker\.sh' "$u" || return 1
  ! as_root grep -q '^Restart=' "$u"
}

# fh_deb_unit_db -- our unit waits for the database it uses. The hub connects
# once, when it starts, and runs without a database if that fails, so with
# MongoDB 4.4 the unit also waits for the port.
fh_deb_unit_db() {
  local u="$SYSTEMD_DIR/federation-hub.service" m=$FEDHUB_MONGO44_UNIT tmp
  as_root grep -q 'federation-hub-broker\.sh' "$u" 2>/dev/null || return 0
  tmp=$(mktemp)
  if fh_mongo44_wanted && ! fh_mongo44_blocked; then
    as_root sed -E "/^After=/s/\bmongod\.service/$m.service/; s/^Requires=mongod\.service\$/Wants=$m.service/" "$u" > "$tmp"
    grep -q '^ExecStartPre=.*/dev/tcp/' "$tmp" || sed -i "/^\[Service\]/a ExecStartPre=/bin/bash -c \"for i in {1..60}; do (exec 3<>/dev/tcp/127.0.0.1/$FEDHUB_MONGO44_PORT) 2>/dev/null \&\& exit 0; sleep 1; done; exit 0\"" "$tmp"
  else
    as_root sed -E "/^After=/s/\b$m\.service/mongod.service/; s/^Wants=$m\.service\$/Requires=mongod.service/; /^ExecStartPre=.*\/dev\/tcp\/127\.0\.0\.1\/$FEDHUB_MONGO44_PORT\)/d" "$u" > "$tmp"
  fi
  if fh_install_file 644 "$FH_ROOT_OWNER" "$u" < "$tmp"; then
    [ "$HAS_SYSTEMD" = 1 ] && as_root systemctl daemon-reload
    fixed "federation-hub.service waits for the hub's database"
  fi
  rm -f "$tmp"
}

fh_deb_unit() { fh_deb_unit_write; fh_deb_unit_db; }

fh_deb_unit_write() {
  local u="$SYSTEMD_DIR/federation-hub.service" bak=""
  if fh_deb_unit_outdated; then
    bak="$u.bak-$(date +%Y%m%d-%H%M%S)"
    as_root cp -p "$u" "$bak" || die "could not back up $u"
  elif fh_deb_real_unit; then
    ok "federation-hub.service present"
    return 0
  fi
  fh_install_file 644 "$FH_ROOT_OWNER" "$u" <<EOF || true
[Unit]
Description=Federation Hub Service
After=network.target mongod.service
Requires=mongod.service

[Service]
Type=simple
WorkingDirectory=$FEDHUB_ROOT/scripts
ExecStart=/bin/bash -c "./federation-hub-policy.sh & ./federation-hub-plugin-manager.sh & ./federation-hub-ui.sh & ./federation-hub-broker.sh & wait -n; exit 1"
Restart=on-failure
RestartSec=10s
User=$FEDHUB_TAK_USER
Group=$(id -gn "$FEDHUB_TAK_USER")
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
  [ "$HAS_SYSTEMD" = 1 ] && as_root systemctl daemon-reload
  if [ -n "$bak" ]; then
    # No restart just for this: the running hub carries on, and the new unit
    # applies from its next start (systemd itself restarts it from then on).
    fixed "upgraded federation-hub.service so systemd restarts the hub if it dies (takes effect at its next restart; old unit kept as $bak)"
    return 0
  fi
  FH_CHANGED=1; fixed "wrote federation-hub.service"
}

fh_deb_authorize() {
  if fh_admin_authorized; then ok "fedhub-admin is an authorised admin"; return 0; fi
  as_user "$FEDHUB_TAK_USER" java -jar "$FEDHUB_ROOT/jars/federation-hub-manager.jar" "$FH_FILES/$FEDHUB_ADMIN_CN.pem" \
    || die "authorising $FEDHUB_ADMIN_CN.pem with federation-hub-manager.jar failed (output above)."
  fh_mark_authorized
  FH_CHANGED=1; fixed "authorised fedhub-admin for the admin UI"
}

fh_deb_ports_up() {
  local p ports
  ports=$(ss -tln 2>/dev/null | awk 'NR > 1 {print $4}')
  for p in "$@"; do
    grep -qE "[:.]$p\$" <<< "$ports" || return 1
  done
}

# fh_deb_wait_ports PORT... -- up to FEDHUB_WAIT_SECS for all of them.
fh_deb_wait_ports() {
  local i
  for ((i = 0; i < FEDHUB_WAIT_SECS; i += 2)); do
    fh_deb_ports_up "$@" && return 0
    sleep 2
  done
  return 1
}

fh_deb_start() {
  local ports kicked=0
  log "Starting Federation Hub"
  if [ "$HAS_SYSTEMD" != 1 ]; then
    MANUAL_RESTARTS+=(federation-hub)
    warn "no systemd: start Federation Hub yourself (cd $FEDHUB_ROOT/scripts and run the four federation-hub-*.sh)"
    return 0
  fi
  systemctl is-enabled --quiet federation-hub 2>/dev/null || { as_root systemctl enable federation-hub >/dev/null 2>&1 && fixed "enabled federation-hub"; }
  if ! unit_active federation-hub; then
    as_root systemctl start federation-hub && fixed "started federation-hub"; kicked=1
  elif [ "${FH_CHANGED:-0}" = 1 ]; then
    as_root systemctl restart federation-hub && fixed "restarted federation-hub to load the changes"; kicked=1
  elif [ "$(systemctl show -p SubState --value federation-hub 2>/dev/null || true)" = exited ]; then
    # RemainAfterExit=yes (04-finish-and-start.sh's unit): "active", but
    # every process of it has gone.
    as_root systemctl restart federation-hub && fixed "restarted federation-hub (it was 'active (exited)': its processes had stopped)"; kicked=1
  fi
  ports=$(fh_expected_ports)
  # shellcheck disable=SC2086
  if fh_deb_wait_ports $ports; then ok "listening on ${ports// /, }"; return 0; fi
  if [ "$kicked" = 0 ]; then
    # Running, but (part of) the hub is dead or hung: one restart.
    as_root systemctl restart federation-hub && fixed "restarted federation-hub (it was running but not listening on ${ports// /, })"
    # shellcheck disable=SC2086
    if fh_deb_wait_ports $ports; then ok "listening on ${ports// /, }"; return 0; fi
  fi
  as_root journalctl -u federation-hub -n 60 --no-pager || true
  die "Federation Hub did not open ports ${ports// /, } within ${FEDHUB_WAIT_SECS}s (log above)."
}

# fh_deb_install [DEB]
fh_deb_install() {
  fh_set_context deb
  fh_deb_preflight "${1:-}"
  fh_deb_prereqs
  fh_deb_package "${1:-}"
  fh_hub_java
  fh_deb_mongo_auth
  fh_certs
  log "Federation Hub configuration"
  fh_configure_ymls
  as_root chown "$FEDHUB_TAK_USER:" "$FH_BROKER_YML" "$FH_UI_YML"
  fh_deb_ui_port_fix
  fh_deb_unit
  fh_deb_authorize
  fh_deb_start
}

# fh_deb_installed -- package present, unit written, certificates made and
# the admin authorised: what --check calls "installed".
fh_deb_installed() {
  fh_set_context deb
  [ -n "$(fh_deb_installed_version)" ] || as_root test -f "$FEDHUB_ROOT/jars/federation-hub-broker.jar" || return 1
  fh_native_ready
}

# fh_native_ready -- the rest of "installed" for either package (context set).
fh_native_ready() {
  fh_deb_real_unit || return 1
  as_root test -s "$FH_FILES/ca.pem" && as_root test -s "$FH_FILES/$FEDHUB_ADMIN_CN.pem" && fh_admin_authorized
}
