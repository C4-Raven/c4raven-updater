# Containers for Federation Hub: which engine (Docker or Podman), how to build
# and fetch images with it, how its containers come back after a reboot, and
# MongoDB 4.4 in a container for CPUs without AVX.
# Sourced by lib/fedhub.sh, so it is there wherever the hub's helpers are.
# shellcheck shell=bash
# shellcheck disable=SC2034,SC2015  # FH_* state is shared with fedhub*.sh; A && B || die is intended

# ---- MongoDB 4.4 (no AVX) ----------------------------------------------------------
# MongoDB 5+ for x86 is built for CPUs with AVX and dies at start without it
# (SERVER-54407); a container doesn't change the CPU. MongoDB 4.4's x86 build
# does not use AVX, and the hub's MongoDB driver (5.5.2 in 5.8) accepts 4.2 and
# newer. Checked 2026-12-04 under QEMU's kvm64, qemu64 and Nehalem CPUs: mongo:4.4
# (4.4.30) runs there, mongo:6.0 stops with an illegal instruction, and the
# hub's own database class connects to 4.4 and does what the hub does.
# 4.4 no longer gets fixes, so it is only reachable from this machine (or the
# hub's own container network) and always asks for a password.
# Pulled by digest, so the registry cannot hand over anything else: the
# multi-arch index of docker.io/library/mongo:4.4 (4.4.30, linux/amd64 and
# linux/arm64/v8), looked up 2026-12-05 from registry-1.docker.io. The offline
# bundle saves it as mongo:4.4 (FEDHUB_MONGO44_TAG, its file name there).
FEDHUB_MONGO44_TAG=docker.io/library/mongo:4.4
FEDHUB_MONGO44_DIGEST=sha256:4be76f674fc4b27859816811b8baa3c51830eb1dbf4ca81a51e26b79edd662ef
FEDHUB_MONGO44_IMAGE="${FEDHUB_MONGO44_IMAGE:-docker.io/library/mongo@$FEDHUB_MONGO44_DIGEST}"
FEDHUB_MONGO44_BASE="${FEDHUB_MONGO44_BASE:-/var/lib/fedhub-mongodb44}"  # db/ and credentials
FEDHUB_MONGO44_PORT="${FEDHUB_MONGO44_PORT:-27117}"   # on 127.0.0.1, for the .deb hub; never clashes with a mongod on 27017
FEDHUB_MONGO44_UNIT=fedhub-mongodb                     # container and systemd unit of the .deb hub
FEDHUB_MONGO_DATA="${FEDHUB_MONGO_DATA:-/var/lib/mongodb}"  # the distribution packages' mongod

# fh_mongo44_wanted -- 0 if this hub's database is (to be) MongoDB 4.4: it
# already is, whatever CPU the machine has now (the data only opens with 4.4),
# or the CPU has no AVX and no MongoDB is running for the .deb hub to use.
fh_mongo44_wanted() {
  as_root test -e "$FEDHUB_MONGO44_BASE/db/WiredTiger" && return 0
  fh_cpu_lacks_avx || return 1
  [ "${MODE:-}" = deb ] && unit_active mongod && return 1
  return 0
}

# fh_old_db_dir -- the folder of the hub's normal database: the release's
# container's, or the packaged mongod's.
fh_old_db_dir() {
  local d=""
  if [ "${MODE:-}" = docker ]; then printf '%s' "$FEDHUB_DOCKER_DB_DIR"; return 0; fi
  d=$(as_root sed -nE 's/^[[:space:]]+dbPath:[[:space:]]*["'\'']?([^"'\''[:space:]]+).*/\1/p' "$MONGOD_CONF" 2>/dev/null | head -n 1 || true)
  printf '%s' "${d:-$FEDHUB_MONGO_DATA}"
}

# fh_db_dir_version DIR [LOG] -> the MongoDB (major.minor, e.g. 7.0) that last
# opened the database in DIR, empty when nothing tells. MongoDB only opens a
# database from its own or the previous major version (featureCompatibilityVersion),
# so this is what a reinstall has to match. In order:
#  1. DIR/diagnostic.data: mongod writes its buildInfo into every metrics
#     file, so the newest one names the last mongod that ran on DIR. Newest
#     by name (metrics.<UTC time>-NNNNN), not by mtime; metrics.interim is
#     skipped. But the note install-fedhub.sh leaves in DIR ($FH_DB_NOTE)
#     wins when it is newer than that file: a too-new mongod that was
#     started on DIR and refused it may still have written metrics.
#  2. that note, when there are no metrics;
#  3. the last "Build Info" line in mongod's log (LOG).
# Runs as root on a folder others may write to, so it reads only regular
# files (no symlinks, FIFOs or devices: lstat, then O_NOFOLLOW and fstat),
# and at most 4 MB of each (the buildInfo is in a metrics file's first,
# uncompressed chunk).
FH_DB_DIR_VERSION_PY='
import os, re, stat, sys
d, note_name = sys.argv[1], sys.argv[2]
CAP = 4 << 20
def read(path):
    """(the first CAP bytes, mtime) of a regular file; (None, None) otherwise."""
    try:
        if not stat.S_ISREG(os.lstat(path).st_mode):
            return None, None
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None, None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None, None
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            return fh.read(CAP), st.st_mtime
    except OSError:
        return None, None
    finally:
        if fd >= 0:
            os.close(fd)
ddir = os.path.join(d, "diagnostic.data")
names = []
try:
    if stat.S_ISDIR(os.lstat(ddir).st_mode):
        name_re = re.compile(r"metrics\.[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z-[0-9]{5}")
        names = sorted((n for n in os.listdir(ddir) if name_re.fullmatch(n)), reverse=True)
except OSError:
    pass
note, note_mtime = None, None
data, mt = read(os.path.join(d, note_name))
if data is not None:
    m = re.fullmatch(rb"\s*([0-9]+\.[0-9]+)\s*", data[:64])
    if m:
        note, note_mtime = m.group(1).decode(), mt
newest_mtime = None
if names:
    _, newest_mtime = read(os.path.join(ddir, names[0]))
if note and (newest_mtime is None or note_mtime > newest_mtime):
    print(note)
    sys.exit(0)
# buildInfo is a BSON document whose first field is the string "version".
pat = re.compile(rb"buildInfo\x00.{4}(?:.{0,64}?)\x02version\x00.{4}([0-9]+\.[0-9]+)\.[0-9]", re.S)
for n in names[:4]:
    data, _ = read(os.path.join(ddir, n))
    if data is None:
        continue
    found = pat.findall(data)
    if found:
        print(found[-1].decode())
        sys.exit(0)
if note:
    print(note)
'
fh_db_dir_version() {
  local d=$1 log=${2:-} v
  as_root test -d "$d" || return 0
  v=$(as_root python3 -I -c "$FH_DB_DIR_VERSION_PY" "$d" "${FH_DB_NOTE:-.c4raven-mongodb-version}" 2>/dev/null || true)
  if [ -z "$v" ] && ! command -v python3 >/dev/null 2>&1; then
    v=$(as_root cat "$d/${FH_DB_NOTE:-.c4raven-mongodb-version}" 2>/dev/null | head -n 1 || true)
  fi
  if [ -z "$v" ] && [ -n "$log" ]; then
    v=$(as_root grep -oE '"buildInfo":\{"version":"[0-9]+\.[0-9]+' "$log" 2>/dev/null | tail -n 1 | grep -oE '[0-9]+\.[0-9]+$' || true)
  fi
  [[ "$v" =~ ^[0-9]+\.[0-9]+$ ]] && printf '%s' "$v"
  return 0
}

# fh_mongo44_blocked -- 0 if the hub would need MongoDB 4.4 here but already
# has a database from a newer MongoDB: the machine lost AVX, and only the admin
# can say whether to give it back or to start again with an empty database
# (RAVEN_FEDHUB_NEW_DATABASE=1).
fh_mongo44_blocked() {
  [ "${RAVEN_FEDHUB_NEW_DATABASE:-0}" = 1 ] && return 1
  as_root test -e "$FEDHUB_MONGO44_BASE/db/WiredTiger" && return 1
  fh_mongo44_wanted && as_root test -e "$(fh_old_db_dir)/WiredTiger"
}

# fh_mongo44_guard -- stop before anything is changed.
fh_mongo44_guard() {
  fh_mongo44_blocked || return 0
  die "Federation Hub's database in $(fh_old_db_dir) was made by MongoDB 5 or newer, which needs a CPU with AVX, and this CPU has none (as the operating system sees it). Nothing was changed. Set the VM's CPU type to \"host\" (or any type that passes AVX through), start the VM again, and re-run. Or, to leave that database where it is and start with a new, empty one (MongoDB 4.4), run: RAVEN_FEDHUB_NEW_DATABASE=1 $FH_SELF"
}

# fh_mongo44_notice OLD_DATA_DIR -- say plainly what is being used and why.
fh_mongo44_notice() {
  if as_root test -e "$FEDHUB_MONGO44_BASE/db/WiredTiger"; then
    ok "database: MongoDB 4.4 in a container ($FEDHUB_MONGO44_BASE)"
    fh_cpu_lacks_avx || ok "this CPU has AVX now; the hub keeps its MongoDB 4.4 database (docs/details.md says how to move to a current MongoDB)"
    return 0
  fi
  warn "this CPU has no AVX (as the operating system sees it), so current MongoDB can't run here. Using MongoDB 4.4 in a container instead. It works with Federation Hub but no longer gets security fixes, so it only accepts connections from this machine, with a password. To use a current MongoDB, set the VM's CPU type to \"host\" before installing."
  if as_root test -e "$1/WiredTiger"; then
    warn "$1 holds a database from a newer MongoDB, which 4.4 can't open. It is left untouched and the hub starts with an empty one (the hub only keeps the last few days of mission updates there; certificates, partners and policies are elsewhere)."
  fi
}

# fh_mongo44_run CONTAINER NETWORK_ARGS... -- MONGOD_ARGS... : the container,
# created if missing. --auth from the first start.
fh_mongo44_run() {
  local name=$1 net=(); shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do net+=("$1"); shift; done
  shift
  # Its folder was moved away: it would go on writing to it there.
  if fh_docker_exists container "$name" && ! as_root test -e "$FEDHUB_MONGO44_BASE/db"; then fh_ctr_set_aside "$name"; fi
  if fh_docker_exists container "$name"; then
    if fh_docker_running "$name"; then ok "container $name running"
    else fh_ctr start "$name" >/dev/null && fixed "started $name"; FH_CHANGED=1; fi
    return 0
  fi
  fh_ctr_image "$FEDHUB_MONGO44_IMAGE" "$FEDHUB_MONGO44_TAG" || die "could not get the MongoDB 4.4 image $FEDHUB_MONGO44_IMAGE (output above)."
  as_root mkdir -p "$FEDHUB_MONGO44_BASE/db"
  fh_ctr run -d --restart unless-stopped --label c4raven.mongo=4.4 \
    -v "$FEDHUB_MONGO44_BASE/db:/data/db:z" "${net[@]}" \
    --name "$name" "$FH_IMAGE_REF" mongod --auth --quiet "$@" >/dev/null \
    || die "starting $name failed (output above)."
  FH_CHANGED=1
  fixed "started MongoDB 4.4 ($name, data in $FEDHUB_MONGO44_BASE/db)"
}

# fh_mongo44_user CONTAINER PORT -- the database user from the broker config
# exists and logs in. The first user can be created from inside the container
# without logging in; after that MongoDB refuses, and only the login counts.
# The script with the password goes in on stdin, never on a command line.
# 0 = logged in, 2 = refused, 4 = no password in the config, 3 = no answer.
fh_mongo44_login() {
  as_root python3 -I - "$FH_BROKER_YML" "$FH_ENGINE" "$1" "$2" <<'PY'
import json, re, subprocess, sys
yml, engine, name, port = sys.argv[1:5]

def get(key):
    for line in open(yml):
        m = re.match(key + r":(.*)$", line.rstrip("\r\n"))
        if m:
            v = m.group(1).strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            return v
    return ""

user, pw = get("dbUsername") or "martiuser", get("dbPassword")
if not pw:
    sys.exit(4)
js = ("var u = %s, p = %s, a = db.getSiblingDB('admin'), r = 2;\n"
      "try { a.createUser({user: u, pwd: p, roles: [{role: 'root', db: 'admin'}]}); } catch (e) {}\n"
      "try { if (a.auth(u, p)) r = 0; } catch (e) {}\n"
      "quit(r);\n") % (json.dumps(user), json.dumps(pw))
try:
    r = subprocess.run([engine, "exec", "-i", name, "mongo", "--quiet", "--norc", "--port", port, "admin"],
                       input=js.encode(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
except (OSError, subprocess.TimeoutExpired):
    sys.exit(3)
sys.exit(r.returncode if r.returncode in (0, 2) else 3)
PY
}
fh_mongo44_user() {
  local i rc
  for ((i = 0; ; i += 2)); do
    rc=0; fh_mongo44_login "$@" || rc=$?
    case "$rc" in 0|2|4) break ;; esac
    [ "$i" -lt "$FEDHUB_MONGO_WAIT_SECS" ] || break
    sleep 2
  done
  case "$rc" in
    0) ok "MongoDB 4.4: the hub's database user logs in" ;;
    2) die "the database in $FEDHUB_MONGO44_BASE/db refuses the user in $FH_BROKER_YML. Set dbUsername/dbPassword there to the ones it was created with (a copy is in $FEDHUB_MONGO44_BASE/credentials), or move $FEDHUB_MONGO44_BASE aside and remove the container ($FH_ENGINE rm -f $1) to start with an empty one, then re-run." ;;
    4) die "$FH_BROKER_YML has no dbPassword." ;;
    *) fh_ctr logs --tail 30 "$1" || true
       die "MongoDB 4.4 is not answering in the container $1 (log above)." ;;
  esac
}

# ---- the engine ----------------------------------------------------------------------
# FH_ENGINE is docker or podman (empty: none chosen yet). Both run as root, so
# their containers share the host's folders and ports the same way.
# RAVEN_FEDHUB_ENGINE=docker|podman chooses one for a new hub.
FH_ENGINE=""
FH_IMG=""    # prefix of locally built images: podman names them localhost/...
FH_PODMAN_HELPERS="${FH_PODMAN_HELPERS:-/usr/libexec/podman /usr/lib/podman /usr/local/libexec/podman}"

# podman leaves a monitor process behind for every container it starts, which
# would keep the updater's lock (descriptor 9) and the terminal open with it:
# every later run would say "already running". Don't hand them over.
fh_ctr() {
  (
    exec 9>&-
    [ -z "$FH_TTY_FD" ] || exec {FH_TTY_FD}<&-
    as_root "${FH_ENGINE:-docker}" "$@"
  )
}
fh_engine_use() {
  FH_ENGINE=$1
  if [ "$1" = podman ]; then FH_IMG=localhost/; else FH_IMG=""; fi
}

# `docker` that is really podman (RHEL's podman-docker).
fh_docker_is_podman() { grep -qi podman <<< "$(docker --version 2>/dev/null || true)"; }

# Docker from the snap store: /snap/bin/docker, or the snap installed at all
# (its daemon would own /var/run/docker.sock even beside docker.io). It is
# confined to folders under /home, so it can't mount the hub's.
fh_docker_is_snap() {
  local p
  p=$(command -v docker 2>/dev/null || true)
  case "$p" in /snap/*) return 0 ;; esac
  command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1
}
fh_have_docker() { command -v docker >/dev/null 2>&1 && ! fh_docker_is_podman && ! fh_docker_is_snap; }

# Container names are looked up by the hub (hub-db), which podman does from
# version 4 on (netavark and aardvark-dns). The .deb hub's database uses the
# host's network and needs no names.
fh_have_podman() {
  local v
  command -v podman >/dev/null 2>&1 || return 1
  [ "${MODE:-}" = deb ] && return 0
  v=$(podman --version 2>/dev/null | sed -n 's/.*version \([0-9][0-9]*\).*/\1/p' | head -n 1)
  [ "${v:-0}" -ge 4 ]
}

fh_engine_has_hub() {
  local names
  names=$(as_root "$1" ps -a --format '{{.Names}}' 2>/dev/null || true)
  grep -qE "^(fedhub(-db)?-[0-9]|$FEDHUB_MONGO44_UNIT\$)" <<< "$names"
}

# fh_engine_hub_before -- something a container hub leaves behind is on this
# machine, even if its containers can't be seen (or were removed to upgrade).
fh_engine_hub_before() {
  if [ "${MODE:-}" = deb ]; then as_root test -e "$FEDHUB_MONGO44_BASE/db" || as_root test -f "$SYSTEMD_DIR/$FEDHUB_MONGO44_UNIT.service"
  else [ -n "$(fh_docker_unpacked_version)" ] || as_root test -e "$FEDHUB_DOCKER_DB_DIR"; fi
}

# fh_engine_detect -- the engine to use out of those installed. An existing hub
# keeps its engine: a second one would open the same database folder. That is
# the engine remembered in the answers file, else the one that has the hub's
# containers, else Docker (all there was before engines were remembered); a
# stopped Docker can hide a hub, so it is never passed over for podman. A new
# hub gets RAVEN_FEDHUB_ENGINE, else Docker, else podman.
# Changes nothing. 1 = none installed, or FH_ENGINE_PROBLEM says what is wrong.
FH_ENGINE_PROBLEM=""
fh_engine_detect() {
  local d=0 p=0 up=0 hd=0 hp=0 before=0 owner="" want=${RAVEN_FEDHUB_ENGINE:-}
  [ -n "$FH_ENGINE" ] && return 0
  FH_ENGINE_PROBLEM=""
  fh_have_docker && d=1
  fh_have_podman && p=1
  fh_engine_hub_before && before=1
  [ "$before" = 0 ] || owner=$(answers_get RAVEN_FEDHUB_ENGINE)
  if [ -z "$owner" ]; then
    [ "$d" = 1 ] && as_root docker info >/dev/null 2>&1 && up=1
    [ "$up" = 1 ] && fh_engine_has_hub docker && hd=1
    [ "$p" = 1 ] && fh_engine_has_hub podman && hp=1
    if [ "$hd$hp" = 11 ]; then
      FH_ENGINE_PROBLEM="both Docker and Podman have Federation Hub containers. Remove the ones you don't use (sudo docker ps -a; sudo podman ps -a) and re-run."
    elif [ "$hd" = 1 ]; then owner=docker
    elif [ "$d$up" = 10 ] && { [ "$hp" = 1 ] || { [ "$before" = 0 ] && [ "$want" = podman ] && [ "${MODE:-}" != deb ]; }; }; then
      FH_ENGINE_PROBLEM="Docker is installed but not running, so it can't be checked for an existing Federation Hub. Start it (sudo systemctl start docker) and re-run."
    elif [ "$hp" = 1 ]; then owner=podman
    elif [ "$before" = 1 ]; then owner=docker
    elif [ -z "$want" ] && [ "$d$up$p" = 101 ] && [ "${MODE:-}" = deb ]; then want=podman   # a new database; Docker can't have one
    fi
    [ -z "$FH_ENGINE_PROBLEM" ] || return 1
  fi
  if [ -n "$owner" ]; then
    case "$owner$d$p" in
      docker1?|podman?1) fh_engine_use "$owner"; return 0 ;;
    esac
    FH_ENGINE_PROBLEM="this Federation Hub's containers belong to $owner, which is missing here or can't be used (Docker from the snap store, Podman older than 4). Install $owner again and re-run. If that hub is gone for good, set RAVEN_FEDHUB_ENGINE=docker or podman in $ANSWERS_FILE."
    return 1
  fi
  case "$want" in
    docker|podman) command -v "$want" >/dev/null 2>&1 || return 1
                   fh_engine_use "$want"; return 0 ;;
  esac
  if [ "$d" = 1 ]; then fh_engine_use docker
  elif [ "$p" = 1 ]; then fh_engine_use podman
  else return 1; fi
}

# fh_engine -- an engine that works: what is installed, else podman on
# RHEL/Rocky (it comes with the distribution; nothing is replaced), where
# Docker is the unusable snap, and for the .deb hub's database; else docker.io.
fh_engine() {
  log "Container engine"
  if fh_engine_detect; then
    ok "$FH_ENGINE present ($("$FH_ENGINE" --version 2>/dev/null | head -n 1))"
  elif [ -n "$FH_ENGINE_PROBLEM" ]; then die "$FH_ENGINE_PROBLEM No container was changed."
  elif [ "$DISTRO_FAMILY" = rhel ]; then
    pkg_install podman || die "installing podman failed (output above)."
    fh_engine_use podman; fixed "installed podman"
  elif { [ "${MODE:-}" = deb ] || fh_docker_is_snap; } && pkg_install podman && fh_have_podman; then
    fh_engine_use podman; fixed "installed podman"
  elif fh_docker_is_snap; then
    die "Docker here is the snap package (snap list docker), which is confined to folders under /home and can't mount the hub's, and this system's podman is missing or older than version 4. Remove the snap (sudo snap remove docker -- this deletes its own containers and images) and re-run; the installer then installs the distribution's docker.io."
  else
    pkg_install docker.io || die "installing docker.io failed (output above)."
    # BuildKit's builder, where the distro has it; the legacy builder works too.
    pkg_install docker-buildx >/dev/null 2>&1 || true
    fh_engine_use docker; fixed "installed docker.io"
  fi
  if [ "$FH_ENGINE" = podman ]; then
    [ "${MODE:-}" = deb ] || fh_podman_dns
  elif [ "$HAS_SYSTEMD" = 1 ]; then
    unit_active docker || { as_root systemctl enable --now docker && fixed "started docker"; } || die "docker would not start: sudo journalctl -u docker -n 50"
  fi
  fh_ctr info >/dev/null 2>&1 || die "$FH_ENGINE is not answering (sudo $FH_ENGINE info)."
  answers_set RAVEN_FEDHUB_ENGINE "$FH_ENGINE"
}

# aardvark-dns answers container names on podman networks; a minimal install
# (no recommended packages) can lack it.
fh_podman_dns() {
  local d
  for d in $FH_PODMAN_HELPERS; do [ -x "$d/aardvark-dns" ] && return 0; done
  pkg_install aardvark-dns && fixed "installed aardvark-dns (container names for podman)" \
    || warn "aardvark-dns is not installed, so the hub may not find its database by name (hub-db)"
}

# ---- images --------------------------------------------------------------------------
# RAVEN_FEDHUB_IMAGES is a folder of saved images (the offline bundle's):
# docker.io/library/mongo:4.4 is docker.io_library_mongo_4.4.tar there.
fh_image_file() { printf '%s/%s.tar' "${RAVEN_FEDHUB_IMAGES:-}" "$(tr '/:' '__' <<< "$1")"; }

# fh_ctr_image REF [SAVED] -- REF (fully qualified) is here: present, loaded,
# or pulled. FH_IMAGE_REF: the name to run it by.
# REF may be name@sha256:... (pulled by that digest). An offline bundle keeps
# images under their tag, SAVED (default REF), and `docker save` keeps no
# registry digest, so an image loaded from the bundle is run by that tag: the
# bundle itself is the checked copy then.
FH_IMAGE_REF=""
fh_ctr_image() {
  local f saved=${2:-$1}
  FH_IMAGE_REF=$1
  fh_docker_exists image "$1" && return 0
  f=$(fh_image_file "$saved")
  if [ -n "${RAVEN_FEDHUB_IMAGES:-}" ] && [ -f "$f" ]; then
    FH_IMAGE_REF=$saved
    fh_docker_exists image "$saved" && return 0
    fh_ctr load -i "$f" >/dev/null && fixed "loaded the image $saved"
  elif [ "${RAVEN_OFFLINE_INSTALL:-0}" = 1 ]; then
    echo "the image $saved is not in the offline bundle (${f##*/})" >&2
    return 1
  else
    retry fh_ctr pull "$1" >/dev/null && fixed "downloaded the image $1"
  fi
}

# fh_dockerfile_adapt [offline]  (Dockerfile on stdin) -- base images with
# their full docker.io/... names: podman refuses, or asks about, short ones
# (FROM mongo:6.0). "offline" also drops RUN steps that install packages:
# the release's only add editors and network tools the hub doesn't use.
fh_dockerfile_adapt() {
  awk -v offline="${1:-}" '
    function full(r,   h) {
      if (r == "scratch" || r ~ /\$/ || (r in stage)) return r
      if (index(r, "/") == 0) return "docker.io/library/" r
      h = substr(r, 1, index(r, "/") - 1)
      return (h ~ /[.:]/ || h == "localhost") ? r : "docker.io/" r
    }
    function emit(s,   n, w, i) {
      if (toupper(s) ~ /^[ \t]*FROM[ \t]/) {
        n = split(s, w, /[ \t]+/); i = (w[1] == "") ? 3 : 2
        while (w[i] ~ /^--/) i++
        w[i] = full(w[i])
        if (toupper(w[i + 1]) == "AS") stage[w[i + 2]] = 1
        s = "FROM"
        for (i = (w[1] == "") ? 3 : 2; i <= n; i++) if (w[i] != "") s = s " " w[i]
      } else if (offline != "" && toupper(s) ~ /^[ \t]*RUN[ \t]/ && s ~ /(apt|apt-get|dnf|yum|microdnf|apk) /) return
      print s
    }
    { sub(/\r$/, ""); buf = buf $0 }
    /\\$/ { buf = buf "\n"; next }
    { emit(buf); buf = "" }
    END { if (buf != "") emit(buf) }'
}

# fh_ctr_build TAG DOCKERFILE CONTEXT
fh_ctr_build() {
  local tag=$1 file=$2 dir=$3 ref
  if [ "$FH_ENGINE" = podman ] || [ -n "${RAVEN_FEDHUB_IMAGES:-}" ]; then
    as_root cat "$file" | fh_dockerfile_adapt "${RAVEN_FEDHUB_IMAGES:+offline}" | fh_install_file 644 "$FH_ROOT_OWNER" "$file.podman" || true
    file="$file.podman"
    if [ -n "${RAVEN_FEDHUB_IMAGES:-}" ]; then
      while read -r ref; do
        fh_ctr_image "$ref" || die "building $tag needs the image $ref, which this offline bundle doesn't have (a newer Federation Hub release?). Use a bundle built for this release."
      done < <(as_root cat "$file" | awk '$1 == "FROM" && $2 ~ /^docker\.io\// { print $2 }')
    fi
  fi
  retry fh_ctr build -t "$tag" -f "$file" "$dir"
}

# ---- starting again after a reboot -------------------------------------------------------
# fh_ctr_boot UNIT DESCRIPTION CONTAINER... -- Docker's daemon restarts
# containers (--restart unless-stopped); podman has no daemon, so a unit
# starts them at boot, in this order. (Not a quadlet: podman 3 and 4.3, on
# Ubuntu 22.04 and Debian 12, have none.) Also written for Docker when another
# unit waits for this one (the .deb hub's database).
fh_ctr_boot() {
  local unit=$1 desc=$2 c prev="" start="" stop="" bin dep="network-online.target" req=""; shift 2
  [ "$FH_ENGINE" = podman ] && dep="$dep firewalld.service"
  [ "$FH_ENGINE" = docker ] && { dep="$dep docker.service"; req="Requires=docker.service"; }
  if [ "$HAS_SYSTEMD" != 1 ]; then
    warn "no systemd: start the containers yourself after a reboot ($FH_ENGINE start $*)"
    return 0
  fi
  bin=$(command -v "$FH_ENGINE")
  for c in "$@"; do
    # The hub connects to its database once, when it starts: wait for the port.
    [ -z "$start" ] || start="${start}ExecStart=-/bin/bash -c \"for i in {1..60}; do $bin exec $prev bash -c '(exec 3<>/dev/tcp/127.0.0.1/27017)' 2>/dev/null && exit 0; sleep 1; done\""$'\n'
    start="${start}ExecStart=$bin start $c"$'\n'
    prev=$c
    stop="ExecStop=-$bin stop -t 30 $c"$'\n'"$stop"
  done
  if printf '%s\n' "[Unit]" "Description=$desc" "Wants=network-online.target" "After=$dep" ${req:+"$req"} "" \
      "[Service]" "Type=oneshot" "RemainAfterExit=yes" "TimeoutStartSec=300" "$start$stop" \
      "[Install]" "WantedBy=multi-user.target" \
      | fh_install_file 644 "$FH_ROOT_OWNER" "$SYSTEMD_DIR/$unit.service"; then
    as_root systemctl daemon-reload
    fixed "wrote $unit.service (starts the containers at boot)"
  fi
  systemctl is-enabled --quiet "$unit" 2>/dev/null && unit_active "$unit" && return 0
  as_root systemctl enable --now "$unit" >/dev/null 2>&1 && fixed "enabled $unit.service" \
    || warn "could not enable $unit.service; the containers won't start at boot (sudo systemctl enable --now $unit)"
}
