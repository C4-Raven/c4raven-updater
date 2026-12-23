# Shared helpers for update.sh and finish-install.sh. Sourced, not run.
#
# Everything here is safe to call more than once: each repair checks the
# current state first and only changes what is missing or out of date.
# shellcheck shell=bash

# ---- output -----------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_BLU=$'\033[1;34m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'; C_RED=$'\033[1;31m'; C_OFF=$'\033[0m'
else
  C_BLU=''; C_GRN=''; C_YEL=''; C_RED=''; C_OFF=''
fi
log()  { printf '\n%s==>%s %s\n' "$C_BLU" "$C_OFF" "$1"; }
ok()   { printf '%s    ok:%s %s\n' "$C_GRN" "$C_OFF" "$1"; }
fixed(){ printf '%s fixed:%s %s\n' "$C_GRN" "$C_OFF" "$1"; SUMMARY_FIXED+=("$1"); }
warn() { printf '%s  warn:%s %s\n' "$C_YEL" "$C_OFF" "$1" >&2; SUMMARY_WARN+=("$1"); }
die()  { printf '\n%sERROR: %s%s\n' "$C_RED" "$1" "$C_OFF" >&2; exit 1; }
SUMMARY_FIXED=()
SUMMARY_WARN=()

# ---- privilege --------------------------------------------------------------
# Normally run as an ordinary sudo-capable user. Root works too (a Docker
# container usually has no other account, and often no sudo binary).
IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1
if [ "$IS_ROOT" = 0 ] && ! command -v sudo >/dev/null 2>&1; then
  die "sudo is not installed and you are not root. Run this as root or install sudo."
fi

as_root() {
  if [ "$IS_ROOT" = 1 ]; then "$@"; else sudo "$@"; fi
}

# ---- install folder ---------------------------------------------------------
# c4raven-server-setup's install.sh puts new installs in /crw/raven; servers
# installed before that, and every .deb/.rpm/offline package, use /opt/raven.
# RAVEN_HOME (if set) wins, then the `raven` account's home, then whichever of
# the two folders exists. Nothing is ever moved between them.
raven_home_default() {
  local h
  if [ -n "${RAVEN_HOME:-}" ]; then printf '%s\n' "$RAVEN_HOME"; return 0; fi
  h=$(getent passwd "${RAVEN_USER:-raven}" 2>/dev/null | cut -d: -f6 || true)
  if [ -n "$h" ] && [ "$h" != / ] && [ -d "$h" ]; then printf '%s\n' "$h"; return 0; fi
  if [ ! -d /crw/raven ] && [ -d /opt/raven ]; then echo /opt/raven; else echo /crw/raven; fi
}
RAVEN_HOME=$(raven_home_default)

# as_user USER CMD...  -- run CMD (argv, not a string) as USER through a login
# shell, so that user's ~/.local/bin (poetry) is on PATH. `cd /` first: USER
# may not be able to read the directory this script was started from.
as_user() {
  local u=$1; shift
  if [ "$(id -un)" = "$u" ]; then
    (cd / && "$@")
  elif [ "$IS_ROOT" = 1 ]; then
    runuser -u "$u" -- bash -lc "cd / && $(printf '%q ' "$@")"
  else
    sudo -u "$u" -H bash -lc "cd / && $(printf '%q ' "$@")"
  fi
}

# as_user_sh USER 'shell string' -- same, for a pipeline or a cd.
as_user_sh() {
  local u=$1 s=$2
  if [ "$(id -un)" = "$u" ]; then
    (cd / && bash -c "$s")
  elif [ "$IS_ROOT" = 1 ]; then
    runuser -u "$u" -- bash -lc "cd / && $s"
  else
    sudo -u "$u" -H bash -lc "cd / && $s"
  fi
}

as_postgres() {
  as_user_sh postgres "$1"
}

# ---- retries ------------------------------------------------------------------
# retry CMD...  -- up to RETRY_ATTEMPTS tries (default 5), waiting 5s, 10s,
# 20s, 40s between them. For network operations only (git, pip/poetry, yarn,
# curl, apt/dnf): a flaky link or a mirror hiccup should not leave an update
# half done. A deterministic failure still fails, just a minute later.
RETRY_ATTEMPTS="${RETRY_ATTEMPTS:-5}"
retry() {
  local n=1 delay=5 rc
  while true; do
    "$@" && return 0
    rc=$?
    if [ "$n" -ge "$RETRY_ATTEMPTS" ]; then
      printf '%s  warn:%s gave up after %d attempts (exit %d): %s\n' "$C_YEL" "$C_OFF" "$n" "$rc" "$*" >&2
      return "$rc"
    fi
    printf '%s  warn:%s attempt %d/%d failed (exit %d), retrying in %ds: %s\n' \
      "$C_YEL" "$C_OFF" "$n" "$RETRY_ATTEMPTS" "$rc" "$delay" "$*" >&2
    sleep "$delay"
    n=$((n + 1)); delay=$((delay * 2))
  done
}

# ---- distro facts -------------------------------------------------------------
# The same facts c4raven-server-setup's lib/distro.sh derives, kept minimal.
DISTRO_FAMILY=debian
if [ -r "${OS_RELEASE:-/etc/os-release}" ]; then
  # shellcheck disable=SC1090,SC1091
  . "${OS_RELEASE:-/etc/os-release}"
  case " ${ID:-} ${ID_LIKE:-} " in
    *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*) DISTRO_FAMILY=rhel ;;
  esac
fi
# shellcheck disable=SC2034  # used by finish-install.sh
if [ "$DISTRO_FAMILY" = rhel ]; then
  NGINX_SITES_DIR=/etc/nginx/conf.d;      NGINX_SITES_ENABLED_DIR=""
  NGINX_STREAMS_DIR=/etc/nginx/stream.d;  NGINX_STREAMS_ENABLED_DIR=""
  NGINX_CONF_SUFFIX=".conf"
  PKG_MGR=dnf
else
  NGINX_SITES_DIR=/etc/nginx/sites-available
  NGINX_SITES_ENABLED_DIR=/etc/nginx/sites-enabled
  NGINX_STREAMS_DIR=/etc/nginx/streams-available
  NGINX_STREAMS_ENABLED_DIR=/etc/nginx/streams-enabled
  NGINX_CONF_SUFFIX=""
  PKG_MGR=apt
fi
# shellcheck disable=SC2034
NGINX_CONF=/etc/nginx/nginx.conf
nginx_site_file()   { printf '%s/%s%s' "$NGINX_SITES_DIR" "$1" "$NGINX_CONF_SUFFIX"; }
nginx_stream_file() { printf '%s/%s%s' "$NGINX_STREAMS_DIR" "$1" "$NGINX_CONF_SUFFIX"; }

# pkg_install PKG...  -- with retries; apt never prompts.
pkg_install() {
  if [ "$PKG_MGR" = apt ]; then
    retry as_root env DEBIAN_FRONTEND=noninteractive apt-get update -q || true
    retry as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@"
  else
    retry as_root dnf install -y -q "$@"
  fi
}

# ---- what the web UI build needs ---------------------------------------------------
# ui_build_tools OWNER -- sets COREPACK to a corepack OWNER can run, after making
# sure node is new enough for the UI build (20.19+, 22.12+ or 23+).
#   - EL's default nodejs module stream is 18: switch it to 22.
#   - EL's nodejs has no corepack. The .rpm's setup installs it with npm into
#     /usr/local/bin, which is on neither sudo's nor a system account's PATH.
ui_build_tools() {
  local owner=$1
  local node_ok='node -e "const [a, b] = process.versions.node.split(\".\").map(Number); process.exit((a === 20 && b >= 19) || (a === 22 && b >= 12) || a >= 23 ? 0 : 1)"'
  if ! as_user_sh "$owner" "$node_ok" >/dev/null 2>&1; then
    if [ "$DISTRO_FAMILY" = rhel ]; then
      if ! retry as_root dnf -y -q module switch-to nodejs:22 || ! pkg_install nodejs npm; then
        die "Could not install Node.js 22 (output above), which the web UI build needs. The old UI is still deployed."
      fi
      fixed "installed Node.js 22 (module stream nodejs:22)"
    else
      die "The web UI build needs Node.js 22 (or 20.19+); $owner has $(as_user_sh "$owner" 'node --version' 2>/dev/null || echo none). Install it from https://deb.nodesource.com and re-run. The old UI is still deployed."
    fi
  fi
  COREPACK=$(as_user_sh "$owner" 'command -v corepack' 2>/dev/null | tail -n 1 || true)
  [ -n "$COREPACK" ] || [ ! -x /usr/local/bin/corepack ] || COREPACK=/usr/local/bin/corepack
  if [ -z "$COREPACK" ]; then
    command -v npm >/dev/null 2>&1 || pkg_install npm || true
    retry as_root npm install -g corepack >/dev/null \
      || die "corepack (which runs the yarn version c4raven-ui pins) could not be installed. Try: sudo npm install -g corepack"
    COREPACK="$(as_root npm prefix -g)/bin/corepack"
    fixed "installed corepack"
  fi
}

# ---- systemd or not -------------------------------------------------------------
# Inside a container whose PID 1 is not systemd (plain `docker run`), there is
# no service manager to restart anything with. Don't crash on that: do every
# step that doesn't need it, and list what the user has to (re)start by hand.
# RAVEN_NO_SYSTEMD=1 forces this mode (tests use it).
# RAVEN_ASSUME_SYSTEMD=1 (tests, with a stub systemctl) forces the opposite.
HAS_SYSTEMD=0
if [ "${RAVEN_ASSUME_SYSTEMD:-0}" = 1 ]; then
  HAS_SYSTEMD=1
elif [ "${RAVEN_NO_SYSTEMD:-0}" != 1 ] && [ -d /run/systemd/system ] \
   && [ "$(cat /proc/1/comm 2>/dev/null)" = systemd ] && command -v systemctl >/dev/null 2>&1; then
  HAS_SYSTEMD=1
fi
MANUAL_RESTARTS=()

systemd_notice() {
  [ "$HAS_SYSTEMD" = 1 ] && return 0
  warn "PID 1 is not systemd ($(cat /proc/1/comm 2>/dev/null || echo unknown)) -- this looks like a container started without systemd. Service restarts are skipped; you will get a list of what to restart yourself at the end. For a fully managed container, run it with systemd as PID 1 (see c4raven-server-setup's tests/images Dockerfiles)."
}

unit_exists() {
  [ "$HAS_SYSTEMD" = 1 ] || { [ -f "/etc/systemd/system/$1.service" ] || [ -f "/etc/systemd/system/$1" ] || [ -f "/lib/systemd/system/$1.service" ] || [ -f "/usr/lib/systemd/system/$1.service" ]; return; }
  systemctl cat "$1" >/dev/null 2>&1
}
unit_active() {
  [ "$HAS_SYSTEMD" = 1 ] || return 1
  systemctl is-active --quiet "$1" 2>/dev/null
}
unit_state() {
  if [ "$HAS_SYSTEMD" = 1 ]; then systemctl is-active "$1" 2>/dev/null || true; else echo "unmanaged"; fi
}
svc() {
  # svc ACTION UNIT...   (restart|start|stop|enable|reload|daemon-reload)
  local action=$1; shift
  if [ "$HAS_SYSTEMD" = 1 ]; then
    if [ "$action" = daemon-reload ]; then as_root systemctl daemon-reload; else as_root systemctl "$action" "$@"; fi
  else
    case "$action" in
      restart|start|reload) local u; for u in "$@"; do MANUAL_RESTARTS+=("$u"); done ;;
    esac
    return 0
  fi
}

# ---- is this updater current? ------------------------------------------------------
# update.sh does not update itself, and an old checkout silently misses every
# fix that lives here (a new unit, a repair). updater_behind DIR prints how many
# commits DIR's checkout is behind its upstream; nothing, status 1, when that
# can't be told (not a git checkout, no upstream, offline, a repo owned by
# another user under sudo).
# upstream_rewritten DIR REF [RUN...] -- true when DIR can't fast-forward to REF only because the
# upstream history was rewritten (new commit ids for the same project, e.g. a history scrub):
# nothing is modified, and HEAD is upstream's own commit under its new id -- REF's history has a
# commit with HEAD's exact author and committer timestamps (a rewrite keeps both; a commit made on
# this machine never matches), or HEAD sits in an earlier position of REF (its reflog). Then every
# local commit was upstream's and moving to REF loses nothing. RUN (e.g. as_app) runs git.
upstream_rewritten() {
  local dir=$1 ref=$2 old stamp; shift 2
  [ -z "$(${@+"$@"} git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null)" ] || return 1
  # A plain fast-forward (or nothing to do) isn't a rewrite
  ${@+"$@"} git -C "$dir" merge-base --is-ancestor HEAD "$ref" 2>/dev/null && return 1
  stamp=$(${@+"$@"} git -C "$dir" log -1 --format='%at %ct' HEAD 2>/dev/null) || return 1
  [ -n "$stamp" ] || return 1
  ${@+"$@"} git -C "$dir" log --format='%at %ct' "$ref" -- 2>/dev/null | grep -qxF "$stamp" && return 0
  # Every earlier value of REF, read entry by entry with REF@{N}: `git reflog
  # show` can drop entries when walking (seen with git 2.51: a clone entry and
  # a forced fetch made in the same second), and that would hide the very
  # entry that proves HEAD came from upstream.
  local i=0
  while [ "$i" -lt 1000 ] && old=$(${@+"$@"} git -C "$dir" rev-parse -q --verify "$ref@{$i}^{commit}" 2>/dev/null); do
    ${@+"$@"} git -C "$dir" merge-base --is-ancestor HEAD "$old" 2>/dev/null && return 0
    i=$((i + 1))
  done
  return 1
}

# follow_rewritten_upstream DIR REF [RUN...] -- after upstream_rewritten: keep the old commits on a
# branch (pre-rewrite-<short id>) and move the checkout onto REF. Prints the old short id.
follow_rewritten_upstream() {
  local dir=$1 ref=$2 old; shift 2
  old=$(${@+"$@"} git -C "$dir" rev-parse --short HEAD)
  ${@+"$@"} git -C "$dir" branch -f "pre-rewrite-$old" HEAD >/dev/null
  ${@+"$@"} git -C "$dir" reset -q --hard "$ref"
  printf '%s\n' "$old"
}

# ---- an updater that is not a git checkout ----
# The Rocky 9 downloads install a copy in /usr/local/lib/c4raven-updater. Its
# SNAPSHOT file holds the date of the commit it was packed from (git fills it
# in when packing), and GitHub's archive of master carries the same file.
UPDATER_TARBALL="${UPDATER_TARBALL:-https://github.com/C4-Raven/c4raven-updater/archive/refs/heads/master.tar.gz}"
snapshot_time() {
  local t=0
  [ ! -f "$1/SNAPSHOT" ] || read -r t _ < "$1/SNAPSHOT" || true
  case "$t" in ''|*[!0-9]*) t=0 ;; esac   # not filled in: unknown, so oldest
  printf '%s\n' "$t"
}

# updater_snapshot_check DIR SCRIPT [ARGS...] -- updater_self_check for such a
# copy: when master is newer, offer to replace DIR with it (the old copy stays
# beside it as DIR.previous) and start SCRIPT again.
# RAVEN_UPDATER_SELF_UPDATE=1 does it without asking.
updater_snapshot_check() {
  local dir=$1 script=$2 tty=${UPDATER_TTY:-/dev/tty} new ans=n
  shift 2
  if as_root test -L "$RAVEN_HOME/venv" && ! as_root test -d "$RAVEN_HOME/c4raven-server/.git"; then
    ok "this updater came with the offline download; a newer download brings a newer one"
    return 0
  fi
  new=$(mktemp -d)
  if ! (set -o pipefail; curl -fsSL --connect-timeout 10 --max-time 120 "$UPDATER_TARBALL" 2>/dev/null \
        | tar -xz --no-same-owner --strip-components=1 -C "$new" 2>/dev/null) || [ ! -f "$new/update.sh" ]; then
    rm -rf "$new"
    ok "could not check whether this updater is current (GitHub is not reachable)"
    return 0
  fi
  if [ "$(snapshot_time "$new")" -le "$(snapshot_time "$dir")" ]; then
    rm -rf "$new"
    ok "this updater is current"
    return 0
  fi
  if [ "${RAVEN_UPDATER_SELF_UPDATE:-0}" = 1 ]; then
    ans=y
  elif { : < "$tty"; } 2>/dev/null; then
    printf '    There is a newer updater, with fixes this one lacks.\n    Get it and start again? [Y/n] '
    read -r ans < "$tty" || ans=n
  fi
  case "$ans" in
    ""|y|Y|yes|Yes|YES)
      chmod -R u=rwX,go=rX "$new"
      # A copy made here first, so the swap itself is two renames.
      if as_root rm -rf "$dir.new" "$dir.previous" && as_root cp -r "$new" "$dir.new" \
         && as_root chown -R --reference="$dir" "$dir.new" \
         && as_root mv "$dir" "$dir.previous" && as_root mv "$dir.new" "$dir"; then
        rm -rf "$new"
        printf '    Updated the updater (old copy: %s); starting again.\n' "$dir.previous"
        export RAVEN_UPDATER_SELF_CHECK=0
        exec bash "$script" "$@"
      fi
      [ -d "$dir" ] || as_root mv "$dir.previous" "$dir"
      warn "could not replace $dir with the newer updater; carrying on with this one" ;;
    *)
      warn "there is a newer updater, with fixes this one lacks. To get it, run this again and answer y, or set RAVEN_UPDATER_SELF_UPDATE=1" ;;
  esac
  rm -rf "$new"
  return 0
}

updater_behind() {
  local dir=$1
  git -C "$dir" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1 || return 1
  timeout "${UPDATER_FETCH_TIMEOUT:-20}" git -C "$dir" fetch --quiet >/dev/null 2>&1 || return 1
  git -C "$dir" rev-list --count 'HEAD..@{u}' 2>/dev/null || return 1
}

# updater_self_check DIR SCRIPT [ARGS...] -- when DIR is behind: interactively,
# offer to pull and start SCRIPT again with ARGS; otherwise (or on "n") warn
# and carry on. RAVEN_UPDATER_SELF_CHECK=0 skips it (set for the re-run).
updater_self_check() {
  local dir=$1 script=$2 n ans tty=${UPDATER_TTY:-/dev/tty}
  shift 2
  [ "${RAVEN_UPDATER_SELF_CHECK:-1}" = 1 ] || return 0
  if [ ! -e "$dir/.git" ]; then
    updater_snapshot_check "$dir" "$script" "$@"
    return 0
  fi
  if ! n=$(updater_behind "$dir"); then
    ok "could not check whether this updater is current (offline, or no upstream branch)"
    return 0
  fi
  if ! [ "$n" -gt 0 ] 2>/dev/null; then
    ok "this updater is current ($(git -C "$dir" rev-parse --short HEAD 2>/dev/null))"
    return 0
  fi
  if [ -z "$(git -C "$dir" status --porcelain --untracked-files=no 2>/dev/null)" ] && { : < "$tty"; } 2>/dev/null; then
    printf '    This updater is %s commit(s) behind, so fixes in it would be missed.\n    Pull it and start again? [Y/n] ' "$n"
    read -r ans < "$tty" || ans=n
    case "$ans" in
      ""|y|Y|yes|Yes|YES)
        if ! git -C "$dir" pull --ff-only --quiet; then
          local upstream
          upstream=$(git -C "$dir" rev-parse --symbolic-full-name '@{u}' 2>/dev/null) || upstream=""
          if [ -n "$upstream" ] && upstream_rewritten "$dir" "$upstream"; then
            printf '    The updater'"'"'s history was rewritten upstream (same code, new commit ids); moving to it (old commits kept on branch pre-rewrite-%s).\n' \
              "$(follow_rewritten_upstream "$dir" "$upstream")"
          else
            die "git pull --ff-only failed in $dir (above). Fix that, or run with RAVEN_UPDATER_SELF_CHECK=0."
          fi
        fi
        printf '    Pulled the updater (now %s); starting again.\n' "$(git -C "$dir" rev-parse --short HEAD)"
        export RAVEN_UPDATER_SELF_CHECK=0
        exec bash "$script" "$@" ;;
    esac
  fi
  warn "this updater is $n commit(s) behind, so fixes in it are missed. Run: cd $(printf '%q' "$dir") && git pull --ff-only, then run it again"
  return 0
}

# ---- the web UI's "Restart bridge" button ------------------------------------------
# Raven's web app runs unprivileged, so it can't restart fedhub_bridge.service.
# Instead it writes DATA/run/restart-fedhub-bridge, and this root-owned path
# unit sees the write and restarts the bridge. That works when the bridge has
# died, which the bridge's own RabbitMQ restart request can't handle. The app
# user gets no new privilege: all it can do is cause that one restart. The app
# reads the watched file back from systemd (systemctl show -p Paths), so the
# path never has to be set in config.yml as well.
#
# bridge_restart_units SYSTEMD_DIR DATA_DIR APP_USER -- write/enable the units
# when missing or out of date; nothing without systemd.
bridge_restart_units() {
  local sysdir=$1 data=$2 owner=$3 sc tmp u wrote=0
  [ "$HAS_SYSTEMD" = 1 ] || return 0
  sc=$(command -v systemctl)
  as_root install -d -o "$owner" -g "$(id -gn "$owner")" -m 750 "$data/run"
  tmp=$(mktemp -d)
  cat > "$tmp/fedhub_bridge-restart.path" <<EOF
[Unit]
Description=Restart the C4 Raven Federation Hub bridge when an admin asks from the web UI

[Path]
PathChanged=$data/run/restart-fedhub-bridge
Unit=fedhub_bridge-restart.service

[Install]
WantedBy=multi-user.target
EOF
  # reset-failed first: a bridge that systemd gave up on refuses a plain restart.
  cat > "$tmp/fedhub_bridge-restart.service" <<EOF
[Unit]
Description=Restart the C4 Raven Federation Hub bridge (asked for from the web UI)
[Service]
Type=oneshot
ExecStart=-$sc reset-failed fedhub_bridge.service
ExecStart=$sc restart fedhub_bridge.service
EOF
  for u in fedhub_bridge-restart.path fedhub_bridge-restart.service; do
    if ! as_root cmp -s "$tmp/$u" "$sysdir/$u" 2>/dev/null; then
      as_root install -m 644 "$tmp/$u" "$sysdir/$u" || { rm -rf "$tmp"; warn "could not write $sysdir/$u"; return 0; }
      wrote=1
    fi
  done
  rm -rf "$tmp"
  [ "$wrote" = 1 ] && as_root systemctl daemon-reload
  if [ "$wrote" = 1 ] || ! systemctl is-enabled --quiet fedhub_bridge-restart.path 2>/dev/null \
     || ! systemctl is-active --quiet fedhub_bridge-restart.path 2>/dev/null; then
    if as_root systemctl enable --now fedhub_bridge-restart.path >/dev/null 2>&1; then
      fixed "fedhub_bridge-restart.path installed: the web UI's Restart bridge button now works even when the bridge has stopped"
    else
      warn "could not enable fedhub_bridge-restart.path: sudo systemctl enable --now fedhub_bridge-restart.path"
    fi
  else
    ok "fedhub_bridge-restart.path enabled (the web UI can restart the bridge)"
  fi
  return 0
}

# ---- config.yml -----------------------------------------------------------------
# Settings to add to an existing config.yml when it lacks them, one per line:
# KEY<TAB>YAML value. Empty on purpose for 2.3.0: config.yml is loaded after
# the service's environment, so a key written here would silently override an
# admin's env setting, and the app already falls back to raven/defaultconfig.py
# for every key config.yml lacks (RAVEN_CONNECTION_PROFILE_REQUIRE_AUTH
# defaults to True that way). Only list a key here if the code's default is
# NOT what existing installs should get.
NEW_CONFIG_KEYS=""

# Retired values to drop from an existing config.yml, one per line:
# KEY<TAB>sha256 of the exact old value. The server writes every default into
# config.yml on first start, so a default that was later changed survives on
# older servers and overrides the new one. Matching on the hash removes only
# the untouched old default, never a value an admin chose.
#   RAVEN_PLUGIN_REPO: the old third-party plugin index (now no default).
RETIRED_CONFIG_VALUES="RAVEN_PLUGIN_REPO	81627cda4fbf7b3a7ae0940f500a34890df746e170fa2e91923744af06734332"

# config_drop_retired PYTHON CONFIG OWNER -- remove the top-level lines of
# config.yml whose key and value match RETIRED_CONFIG_VALUES (backup first).
# Prints the removed keys.
config_drop_retired() {
  local py=$1 cfg=$2 owner=$3
  [ -n "$RETIRED_CONFIG_VALUES" ] || return 0
  as_user "$owner" "$py" - "$cfg" "$RETIRED_CONFIG_VALUES" <<'PY'
import hashlib, os, re, shutil, sys, time, yaml
path, spec = sys.argv[1], sys.argv[2]
retired = dict(line.split("\t", 1) for line in spec.splitlines() if line.strip())
with open(path) as f:
    lines = f.readlines()
keep, dropped = [], []
for line in lines:
    m = re.match(r"^([A-Za-z0-9_]+):(.*)$", line.rstrip("\n"))
    if m and m.group(1) in retired:
        try:
            value = yaml.safe_load(m.group(2))
        except yaml.YAMLError:
            value = None
        if isinstance(value, str) and hashlib.sha256(value.encode()).hexdigest() == retired[m.group(1)]:
            dropped.append(m.group(1))
            continue
    keep.append(line)
if not dropped:
    sys.exit(0)
before = yaml.safe_load("".join(lines)) or {}
after_text = "".join(keep)
after = yaml.safe_load(after_text) or {}
if {k: v for k, v in before.items() if k not in dropped} != after:
    sys.exit("config.yml did not re-parse the same after the edit; left unchanged")
shutil.copy2(path, f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}")
tmp = f"{path}.tmp-{os.getpid()}"
with open(tmp, "w") as f:
    f.write(after_text)
shutil.copymode(path, tmp)
os.replace(tmp, path)
print(" ".join(dropped))
PY
}

# config_add_keys PYTHON CONFIG_FILE OWNER [ENV_FILE]
# Appends only the missing keys, as text, so admins' formatting and comments
# survive; then re-parses the file and leaves it untouched if that fails.
# A key the service's environment file already sets is skipped too: config.yml
# is loaded after the environment, so writing it there would override the
# admin's choice. Prints one line per key added.
config_add_keys() {
  local py=$1 cfg=$2 owner=$3 envf=${4:-}
  [ -n "$NEW_CONFIG_KEYS" ] || return 0
  as_user "$owner" "$py" - "$cfg" "$NEW_CONFIG_KEYS" "$envf" <<'PY'
import os, shutil, sys, time, yaml
path, spec, envf = sys.argv[1], sys.argv[2], sys.argv[3]
env_keys = set()
if envf and os.path.isfile(envf):
    env_keys = {l.split("=", 1)[0].strip() for l in open(envf) if "=" in l and not l.lstrip().startswith("#")}
with open(path) as f:
    text = f.read()
conf = yaml.safe_load(text) or {}
if not isinstance(conf, dict):
    sys.exit(f"{path} is not a YAML mapping; not touching it")
missing = []
for line in spec.splitlines():
    key, value = line.split("\t", 1)
    if key not in conf and key not in env_keys:
        missing.append((key, yaml.safe_load(value)))
if not missing:
    sys.exit(0)
backup = f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}"
shutil.copy2(path, backup)
add = "" if text.endswith("\n") or not text else "\n"
for key, value in missing:
    add += yaml.safe_dump({key: value}, default_flow_style=False)
tmp = f"{path}.tmp-{os.getpid()}"
with open(tmp, "w") as f:
    f.write(text + add)
shutil.copymode(path, tmp)
check = yaml.safe_load(open(tmp))
if not all(check.get(k) == v for k, v in missing):
    os.unlink(tmp)
    sys.exit("re-parsing config.yml after the edit failed; left unchanged")
os.replace(tmp, path)
for key, value in missing:
    print(f"{key}: {value!r}")
PY
}

# config_get PYTHON CONFIG_FILE OWNER KEY
config_get() {
  as_user "$3" "$1" -c 'import sys, yaml; v = (yaml.safe_load(open(sys.argv[1])) or {}).get(sys.argv[2]); print("" if v is None else v)' "$2" "$4"
}

# config_set PYTHON CONFIG_FILE OWNER KEY VALUE  (string value; safe_dump rewrite,
# which is how install.sh writes config.yml in the first place)
config_set() {
  as_user "$3" "$1" - "$2" "$4" "$5" <<'PY'
import shutil, sys, time, yaml
path, key, value = sys.argv[1:4]
conf = yaml.safe_load(open(path)) or {}
shutil.copy2(path, f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}")
conf[key] = value
with open(path, "w") as f:
    yaml.safe_dump(conf, f)
PY
}

# fix_log_label DIR -- Rocky/RHEL with SELinux: systemd itself opens the services'
# log file, and may write var_log_t but not the usr_t of the rest of /opt (the
# services stop with status=209/STDOUT). Where /crw is an alias of /opt, semanage
# only takes the /opt spelling. RAVEN_SELINUX_FIXUP=false (environment or
# setup.conf) leaves the labels alone.
fix_log_label() {
  local dir=$1 spec
  command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled || return 0
  [ "${RAVEN_SELINUX_FIXUP:-true}" != false ] || return 0
  as_root grep -qsi '^RAVEN_SELINUX_FIXUP=false' /etc/c4raven-server/setup.conf && return 0
  case "$(as_root stat -c %C "$dir" 2>/dev/null)" in *:var_log_t:*) return 0 ;; esac
  for spec in "$dir" "/opt/${dir#/*/}"; do
    as_root semanage fcontext -a -t var_log_t "$spec(/.*)?" 2>/dev/null && break
    as_root semanage fcontext -m -t var_log_t "$spec(/.*)?" 2>/dev/null && break
  done
  as_root restorecon -R "$dir" 2>/dev/null || true
  case "$(as_root stat -c %C "$dir" 2>/dev/null)" in
    *:var_log_t:*) fixed "$dir labelled so that systemd may write the service logs (SELinux)" ;;
    *) warn "could not label $dir var_log_t; with SELinux enforcing the services may stop with status=209/STDOUT" ;;
  esac
}

# fix_log_ownership OWNER DIR [MAIN_LOG] -- systemd (as root) creates a missing
# StandardOutput=append: file as root; the app's error-log viewer reads them
# as OWNER. Make sure the directory and raven.log exist owned by OWNER, and
# chown any log there that isn't.
fix_log_ownership() {
  local owner=$1 dir=$2 main=${3:-} n
  as_root install -d -o "$owner" -g "$(id -gn "$owner")" "$dir"
  fix_log_label "$dir"
  if [ -n "$main" ] && ! as_root test -e "$dir/$main"; then
    as_root install -o "$owner" -g "$(id -gn "$owner")" -m 644 /dev/null "$dir/$main"
  fi
  [ "$(as_root stat -c %U "$dir")" = "$owner" ] || { as_root chown "$owner:" "$dir"; fixed "$dir now owned by $owner"; }
  n=$(as_root find "$dir" -maxdepth 1 -name '*.log*' ! -user "$owner" 2>/dev/null | wc -l)
  [ "$n" -gt 0 ] || return 0
  as_root find "$dir" -maxdepth 1 -name '*.log*' ! -user "$owner" -exec chown "$owner:" {} + \
    && fixed "made $n log file(s) in $dir owned by $owner"
}

# ---- nginx ----------------------------------------------------------------------
# Site files whose blocks do NOT verify a client certificate (raven_* on both
# the install.sh/package layout and the legacy single-user layout).
# Their proxied locations must blank X-Ssl-Cert, or a client could send its own
# header and be taken for the holder of any certificate it likes.
NGINX_NO_MTLS_SITES="raven_http raven_certificate_enrollment raven_certificate_enrollment_domain"
# Sites that carry the WHEP follow-up location (any of them, both layouts).
NGINX_WHEP_SITES="raven_http raven_https"

# Real files (symlinks resolved, de-duplicated) for the given site names.
nginx_real_files() {
  local name dir f seen=" "
  for name in "$@"; do
    for dir in /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/conf.d; do
      for f in "$dir/$name" "$dir/$name.conf"; do
        as_root test -e "$f" || continue
        f=$(as_root readlink -f "$f")
        case "$seen" in *" $f "*) continue ;; esac
        seen="$seen$f "
        printf '%s\n' "$f"
      done
    done
  done
}

# Where the installer's files come from (nginx templates, mediamtx.yml,
# seed_admin.py, and the shared X-Ssl-Cert patcher). A local checkout works
# too: SETUP_REPO_RAW=file:///path/to/c4raven-server-setup
# The repos are private, so a server installed from a local checkout
# (/opt/c4raven-server-setup, as the installation guide does it) can't fetch
# from raw.githubusercontent.com; use that checkout when it is there.
if [ -z "${SETUP_REPO_RAW:-}" ] && [ -f /opt/c4raven-server-setup/install.sh ]; then
  SETUP_REPO_RAW=file:///opt/c4raven-server-setup
  # Keep it current (best effort: offline, the copy as it is still works).
  # Pulled as the checkout's owner, so no root-owned files end up in it; never
  # prompts (no terminal, no credential or host-key questions) and gives up
  # after a minute, so an install or update can't hang here. Skipped on
  # offline installs.
  if [ -d /opt/c4raven-server-setup/.git ] && [ "${RAVEN_OFFLINE_INSTALL:-0}" != 1 ]; then
    _setup_owner=$(stat -c %U /opt/c4raven-server-setup 2>/dev/null || echo root)
    _setup_pull=(env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false
      "GIT_SSH_COMMAND=ssh -oBatchMode=yes -oConnectTimeout=10"
      timeout 60 git -C /opt/c4raven-server-setup pull -q --ff-only)
    if [ "$_setup_owner" = "$(id -un)" ]; then
      "${_setup_pull[@]}" </dev/null >/dev/null 2>&1
    else
      if [ "$IS_ROOT" = 1 ]; then
        runuser -u "$_setup_owner" -- "${_setup_pull[@]}" </dev/null >/dev/null 2>&1
      else
        sudo -n -u "$_setup_owner" "${_setup_pull[@]}" </dev/null >/dev/null 2>&1
      fi
    fi || warn "could not update /opt/c4raven-server-setup (git pull); using it as it is"
    unset _setup_owner _setup_pull
  fi
fi
# Not set and no local checkout: GitHub. Until setup_repo_pin knows which
# release this server runs, that is the master branch.
SETUP_REPO_RAW_BASE="https://raw.githubusercontent.com/C4-Raven/c4raven-server-setup"
SETUP_REPO_GIT="${SETUP_REPO_GIT:-https://github.com/C4-Raven/c4raven-server-setup.git}"
SETUP_REPO_RAW_AUTO=0
[ -n "${SETUP_REPO_RAW:-}" ] || SETUP_REPO_RAW_AUTO=1
SETUP_REPO_RAW="${SETUP_REPO_RAW:-$SETUP_REPO_RAW_BASE/master}"

# python_floor_ok OWNER PYTHON -- 0 if PYTHON, run as OWNER, is in
# c4raven-server's range (python = ">=3.11.5, <3.15"); 1 if it is outside it,
# 2 if it is not there. PY_FLOOR_VERSION: the version it reported.
PY_FLOOR_VERSION=""
# shellcheck disable=SC2034  # PY_FLOOR_VERSION is read by update.sh
python_floor_ok() {
  PY_FLOOR_VERSION=""
  # shellcheck disable=SC2016  # $1 is for the inner bash
  as_user "$1" test -x "$2" 2>/dev/null || as_user "$1" bash -c 'command -v "$1"' _ "$2" >/dev/null 2>&1 || return 2
  PY_FLOOR_VERSION=$(as_user "$1" "$2" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])' 2>/dev/null) || return 1
  as_user "$1" "$2" -c 'import sys; sys.exit(0 if (3, 11, 5) <= sys.version_info[:3] and sys.version_info[:2] < (3, 15) else 1)' 2>/dev/null
}

# setup_repo_pin RELEASE -- fetch the installer's files (lib/distro.sh,
# mediamtx.yml, seed_admin.py, nginx templates, the X-Ssl-Cert patcher,
# Poetry's hashed requirements) from the c4raven-server-setup commit tagged
# for this server's release (v2.5.25 or 2.5.25; anything after X.Y.Z is
# ignored), not from master: master may already be ahead of the code on
# this server, and it can change between two downloads. The tag is resolved
# to its commit once (git ls-remote) and every file comes from that commit.
# Only when SETUP_REPO_RAW was left to default; a release with no tag in the
# setup repo, or no answer from GitHub, keeps master, with a warning.
# A release older than SETUP_REPO_PIN_FLOOR keeps master too: its tag would
# bring back files from before the downloads were pinned and checked (the
# release comes from the app-owned checkout, so it is not trusted to choose
# older root-run files). An offline install (RAVEN_OFFLINE_INSTALL=1, or the
# offline layout, setup_repo_pin_venv) does not ask GitHub; elsewhere the
# question gives up after SETUP_REPO_PIN_TIMEOUT seconds, or sooner when the
# connection stalls.
SETUP_REPO_PIN_FLOOR="${SETUP_REPO_PIN_FLOOR:-2.5.25}"
SETUP_REPO_PIN_TIMEOUT="${SETUP_REPO_PIN_TIMEOUT:-15}"

# version_lt A B -- 0 if version A (X.Y.Z) is older than B.
version_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}
setup_repo_pin() {
  [ "$SETUP_REPO_RAW_AUTO" = 1 ] || return 0
  local tag refs sha
  if [ "${RAVEN_OFFLINE_INSTALL:-0}" = 1 ]; then
    return 0
  fi
  if [[ "${1:-}" =~ ^v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    tag="v${BASH_REMATCH[1]}"
  else
    warn "could not tell which Raven release this is ('${1:-}'); the installer's files come from c4raven-server-setup's master branch"
    return 0
  fi
  if version_lt "${tag#v}" "$SETUP_REPO_PIN_FLOOR"; then
    warn "this server reports Raven $tag, older than v$SETUP_REPO_PIN_FLOOR, the first release the installer's files are pinned for; they come from c4raven-server-setup's master branch"
    return 0
  fi
  refs=$(env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false timeout "$SETUP_REPO_PIN_TIMEOUT" \
    git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=10 \
    ls-remote "$SETUP_REPO_GIT" "refs/tags/$tag" "refs/tags/$tag^{}" </dev/null 2>/dev/null) || refs=""
  # An annotated tag's commit is the ^{} line; a lightweight tag has only one.
  sha=$(awk -v t="refs/tags/$tag^{}" '$2 == t {print $1}' <<< "$refs")
  [ -n "$sha" ] || sha=$(awk -v t="refs/tags/$tag" '$2 == t {print $1}' <<< "$refs")
  if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    warn "c4raven-server-setup has no $tag tag (or GitHub did not answer); the installer's files come from its master branch"
    return 0
  fi
  SETUP_REPO_RAW="$SETUP_REPO_RAW_BASE/$sha"
  SETUP_REPO_RAW_AUTO=0
  ok "installer files: c4raven-server-setup $tag (${sha:0:7})"
}

# setup_repo_pin_checkout DIR OWNER -- setup_repo_pin for the release tag a
# c4raven-server checkout is at (or past: its latest v* tag).
setup_repo_pin_checkout() {
  [ "$SETUP_REPO_RAW_AUTO" = 1 ] || return 0
  setup_repo_pin "$(as_user "$2" git -C "$1" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
}

# setup_repo_pinned_raw DIR OWNER -> the setup repo's raw URL on GitHub for
# the release the c4raven-server checkout DIR is at (setup_repo_pin's choice:
# that release's commit, or master), whatever SETUP_REPO_RAW is set to. For
# a file the admin's own SETUP_REPO_RAW (a local checkout) does not have.
setup_repo_pinned_raw() {
  local saved_raw="$SETUP_REPO_RAW" saved_auto="$SETUP_REPO_RAW_AUTO"
  SETUP_REPO_RAW_AUTO=1
  SETUP_REPO_RAW="$SETUP_REPO_RAW_BASE/master"
  setup_repo_pin_checkout "$1" "$2" >&2
  printf '%s' "$SETUP_REPO_RAW"
  SETUP_REPO_RAW="$saved_raw"
  SETUP_REPO_RAW_AUTO="$saved_auto"
}

# setup_repo_pin_venv PYTHON OWNER -- for the offline layout (a venv from the
# offline package, no checkout): such a server usually has no internet, so
# GitHub is not asked; with SETUP_REPO_PIN_OFFLINE=1 it is, for the installed
# raven package's version.
setup_repo_pin_venv() {
  [ "$SETUP_REPO_RAW_AUTO" = 1 ] || return 0
  [ "${SETUP_REPO_PIN_OFFLINE:-0}" = 1 ] || return 0
  setup_repo_pin "$(as_user "$2" "$1" -c 'from importlib.metadata import version; print(version("raven"))' 2>/dev/null || true)"
}

# nginx_whep_patch FILE -- widen the WHEP follow-up location (setup 4f27bd8)
# so stream paths with slashes (some Android video apps publish to paths
# like live/VIDEO_1) reach MediaMTX.
# Prints what it changed, nothing if there was nothing to do.
nginx_whep_patch() {
  as_root python3 - "$1" <<'PY'
import os, sys
path = sys.argv[1]
old, new = "location ~ ^/[^/]+/whep(/.*)?$ {", "location ~ ^/.+/whep(/.*)?$ {"
s = open(path).read()
n = s.count(old)
if n:
    st = os.stat(path)
    tmp = path + ".c4raven-tmp"
    with open(tmp, "w") as f:
        f.write(s.replace(old, new))
    os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, path)
    print(f"widened the WHEP follow-up location ({n})")
PY
}

# nginx_cache_patch FILE -- in front of every `try_files $uri /index.html;`
# (the web UI's SPA fallback), add the cache rules the templates now carry:
# index.html is never kept by the browser, the hashed /assets/ files are kept
# for a year (setup: "Browsers kept the old UI after an update").
# Prints what it changed, nothing if there was nothing to do.
nginx_cache_patch() {
  as_root python3 - "$1" <<'PY'
import os, re, sys
path = sys.argv[1]
s = open(path).read()
if "location = /index.html" in s:
    sys.exit(0)
pat = re.compile(r"^([ \t]*)try_files \$uri /index\.html;[ \t]*$", re.M)
def block(m):
    i = m.group(1)
    return (
        f"{i}# The web UI is a single-page app: index.html must be fetched fresh after an\n"
        f"{i}# update, the hashed files under /assets/ never change once built.\n"
        f"{i}location = /index.html {{\n{i}        expires -1;\n{i}}}\n"
        f"{i}location /assets/ {{\n{i}        expires 1y;\n{i}}}\n\n" + m.group(0)
    )
out, n = pat.subn(block, s)
if n:
    st = os.stat(path)
    tmp = path + ".c4raven-tmp"
    with open(tmp, "w") as f:
        f.write(out)
    os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, path)
    print(f"added the UI cache rules ({n} server block(s))")
PY
}

# nginx_referrer_patch FILE -- a Referrer-Policy of "same-origin" (the first
# hardening cut) or "no-referrer" strips the Referer from the map's tile
# requests, and OpenStreetMap's tile servers answer those with 403 "Access
# blocked". The templates now send strict-origin-when-cross-origin (the origin
# only, cross-site). Prints what it changed, nothing if there was nothing to do.
nginx_referrer_patch() {
  as_root python3 - "$1" <<'PY'
import os, re, sys
path = sys.argv[1]
s = open(path).read()
pat = re.compile(r'(add_header\s+Referrer-Policy\s+)"?(same-origin|no-referrer)"?(\s+always)?\s*;')
out, n = pat.subn(lambda m: f'{m.group(1)}"strict-origin-when-cross-origin"{m.group(3) or ""};', s)
if n:
    st = os.stat(path)
    tmp = path + ".c4raven-tmp"
    with open(tmp, "w") as f:
        f.write(out)
    os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, path)
    print(f"Referrer-Policy now strict-origin-when-cross-origin ({n} block(s)); OSM tiles need a Referer")
PY
}

# nginx_marti_patch FILE -- the web ports (80/8080 and the certbot domain 443
# blocks cloned from them) proxied /Marti to the app with X-Ssl-Cert blanked, so
# Marti's cert-less routes (contacts, CoT history) answered anyone on the
# internet. Devices use 8443 (client cert) and 8446 (enrollment) instead, and
# the web UI never calls /Marti. Adds `location ^~ /Marti { return 404; }` in
# front of every `location ~ ^/(api|Marti) {`. Prints what it changed.
nginx_marti_patch() {
  as_root python3 - "$1" <<'PY'
import os, sys
path = sys.argv[1]
marker = "location ~ ^/(api|Marti) {"
s = open(path).read()
if "location ^~ /Marti" in s or marker not in s:
    sys.exit(0)
out, n = [], 0
for line in s.splitlines(keepends=True):
    if line.strip() == marker:
        i = line[: len(line) - len(line.lstrip())]
        out.append(
            f"{i}# Marti (device) API only on 8443/8446, never on the web ports\n"
            f"{i}location ^~ /Marti {{\n{i}        return 404;\n{i}}}\n\n"
        )
        n += 1
    out.append(line)
st = os.stat(path)
tmp = path + ".c4raven-tmp"
with open(tmp, "w") as f:
    f.write("".join(out))
os.chmod(tmp, st.st_mode & 0o7777)
os.replace(tmp, path)
print(f"/Marti now 404 on the web ports ({n} server block(s))")
PY
}

# nginx_harden -- bring existing site files in line with the current
# templates, in place (they may have been edited by certbot or the admin, so
# they are never replaced wholesale):
#   - non-mTLS sites: blank client-supplied X-Ssl-Cert, using the setup repo's
#     own lib/nginx_clear_ssl_cert.py so installer and updater patch alike
#   - the WHEP follow-up location regex
#   - the web UI cache rules (index.html uncached, /assets/ for a year)
#   - Referrer-Policy same-origin/no-referrer -> strict-origin-when-cross-origin
#     (OpenStreetMap tiles 403 without a Referer)
#   - /Marti answers 404 on the web ports (audit 2026-11-15)
# Each changed file is first copied to /etc/nginx/raven-backups/<time>/
# (outside nginx's include globs). Then nginx -t: reload on success, restore
# every file on failure. Idempotent.
nginx_harden() {
  command -v nginx >/dev/null 2>&1 || as_root test -x /usr/sbin/nginx || { warn "nginx not installed; skipping the nginx fixes"; return 0; }
  local ts bdir f out n changed=() backups=() nomtls whep patcher bk
  ts=$(date +%Y%m%d-%H%M%S)
  bdir=/etc/nginx/raven-backups/$ts
  # shellcheck disable=SC2086  # space-separated name lists
  nomtls=$(nginx_real_files $NGINX_NO_MTLS_SITES)
  # The MediaMTX TLS front ends (8322/1936) go through the same patcher: it
  # adds proxy_bind 127.0.0.2, so streams pushed through them are not taken
  # for Raven's own 127.0.0.1 publishers (which need no password).
  for f in /etc/nginx/streams-available/mediamtx /etc/nginx/stream.d/mediamtx.conf; do
    as_root test -f "$f" && nomtls=$(printf '%s\n%s' "$nomtls" "$(as_root readlink -f "$f")")
  done
  nomtls=$(printf '%s\n' "$nomtls" | awk 'NF && !seen[$0]++')
  # shellcheck disable=SC2086
  whep=$(nginx_real_files $NGINX_WHEP_SITES)
  if [ -z "$nomtls$whep" ]; then
    warn "no Raven nginx site files found (looked for raven_* in sites-available, sites-enabled, conf.d)"
    return 0
  fi
  backup_once() {
    bk="$bdir/$(echo "$1" | tr / _)"
    as_root test -e "$bk" && return 0
    as_root mkdir -p "$bdir" && as_root cp -a "$1" "$bk" || return 1
    changed+=("$1"); backups+=("$bk")
  }
  if [ -n "$nomtls" ]; then
    patcher=$(mktemp)
    if retry curl -fsSL "$SETUP_REPO_RAW/lib/nginx_clear_ssl_cert.py" -o "$patcher" && grep -q 'def patch' "$patcher"; then
      chmod 644 "$patcher"
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        # Dry run on a copy first, so only files that change get a backup.
        n=$(as_root python3 -c 'import sys, runpy; m = runpy.run_path(sys.argv[1]); print(m.get("patch_all", m["patch"])(open(sys.argv[2]).read())[1])' "$patcher" "$f") || { warn "could not read $f"; continue; }
        [ "$n" -gt 0 ] 2>/dev/null || continue
        backup_once "$f" || { warn "could not back up $f; left it unpatched"; continue; }
        out=$(as_root python3 "$patcher" "$f") || { warn "patching $f failed: $out"; continue; }
        echo "    $out"
      done <<< "$nomtls"
    else
      warn "could not fetch lib/nginx_clear_ssl_cert.py from $SETUP_REPO_RAW, so the X-Ssl-Cert fix was NOT applied. Re-run when GitHub is reachable (or set SETUP_REPO_RAW to a local c4raven-server-setup checkout)."
    fi
    rm -f "$patcher"
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    as_root grep -qF 'location ~ ^/[^/]+/whep(/.*)?$ {' "$f" || continue
    backup_once "$f" || { warn "could not back up $f; left it unpatched"; continue; }
    out=$(nginx_whep_patch "$f") && [ -n "$out" ] && echo "    $f: $out"
  done <<< "$whep"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # shellcheck disable=SC2016  # a literal nginx line, not a shell expansion
    as_root grep -qF 'try_files $uri /index.html;' "$f" || continue
    as_root grep -qF 'location = /index.html' "$f" && continue
    backup_once "$f" || { warn "could not back up $f; left it unpatched"; continue; }
    out=$(nginx_cache_patch "$f") && [ -n "$out" ] && echo "    $f: $out"
  done <<< "$whep"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    as_root grep -qE 'add_header\s+Referrer-Policy\s+"?(same-origin|no-referrer)"?' "$f" || continue
    backup_once "$f" || { warn "could not back up $f; left it unpatched"; continue; }
    out=$(nginx_referrer_patch "$f") && [ -n "$out" ] && echo "    $f: $out"
  done <<< "$whep"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    as_root grep -qF 'location ~ ^/(api|Marti) {' "$f" || continue
    as_root grep -qF 'location ^~ /Marti' "$f" && continue
    backup_once "$f" || { warn "could not back up $f; left it unpatched"; continue; }
    out=$(nginx_marti_patch "$f") && [ -n "$out" ] && echo "    $f: $out"
  done <<< "$whep"
  if [ "${#changed[@]}" -eq 0 ]; then
    ok "nginx sites already have the current fixes"
    return 0
  fi
  if as_root nginx -t >/dev/null 2>&1; then
    nginx_reload
    fixed "nginx: patched ${#changed[@]} site file(s) (originals in $bdir)"
  else
    as_root nginx -t || true
    local i
    for i in "${!changed[@]}"; do as_root cp -a "${backups[$i]}" "${changed[$i]}"; done
    warn "nginx -t rejected the patched files, so every change was rolled back (nginx config is as it was). Copies: $bdir"
    return 1
  fi
}

nginx_reload() {
  if [ "$HAS_SYSTEMD" = 1 ]; then
    if unit_active nginx; then as_root systemctl reload nginx; else as_root systemctl restart nginx || warn "nginx would not start: sudo journalctl -u nginx -n 50"; fi
  elif as_root test -s /run/nginx.pid; then
    as_root nginx -s reload
  else
    MANUAL_RESTARTS+=("nginx")
  fi
}

# ---- Meshtastic, removed in 2.5.29 -----------------------------------------------
# An install from before 2.5.29 may have Meshtastic on: RAVEN_ENABLE_MESHTASTIC
# in config.yml, RabbitMQ's rabbitmq_mqtt plugin with its mqtt.* lines in
# rabbitmq.conf, an nginx stream proxying 8883 (MQTTS) to 127.0.0.1:1883, and
# 8883/tcp open in the firewall. meshtastic_retire switches all of it off; each
# step checks first and does nothing when its item is already gone, so it is
# safe on every run. MESH_ROOT re-roots /etc and /var/lib for the unit tests
# (tests/meshtastic-retire-unit.sh); leave it unset.
MESH_ROOT="${MESH_ROOT:-}"

# meshtastic_config_off PYTHON CONFIG OWNER [ENV_FILE] -- RAVEN_ENABLE_MESHTASTIC
# false in config.yml when it is on there, or when config.yml does not set it
# and ENV_FILE (.raven-secrets.env, loaded first) turns it on. A text edit of
# that one line (a backup first, re-parsed after), like config_drop_retired, so
# comments and formatting stay. Prints what it changed.
meshtastic_config_off() {
  local py=$1 cfg=$2 owner=$3 envf=${4:-} envon=""
  as_root test -f "$cfg" || return 0
  if [ -n "$envf" ] && as_root grep -qsiE '^[[:space:]]*RAVEN_ENABLE_MESHTASTIC=["'\'']?(true|yes|on|1)' "$envf"; then
    envon=1
  fi
  as_user "$owner" "$py" - "$cfg" "$envon" <<'PY'
import os, re, shutil, sys, time, yaml
path, envon = sys.argv[1], sys.argv[2] == "1"
with open(path) as f:
    text = f.read()
conf = yaml.safe_load(text) or {}
if not isinstance(conf, dict):
    sys.exit(f"{path} is not a YAML mapping; not touching it")
key = "RAVEN_ENABLE_MESHTASTIC"
if key in conf:
    if not conf[key] or str(conf[key]).lower() in ("false", "no", "off", "0"):
        sys.exit(0)
    lines = text.splitlines(keepends=True)
    out = [re.sub(r"^RAVEN_ENABLE_MESHTASTIC:.*$", "RAVEN_ENABLE_MESHTASTIC: false", l.rstrip("\n")) + ("\n" if l.endswith("\n") else "")
           if re.match(r"^RAVEN_ENABLE_MESHTASTIC:", l) else l for l in lines]
    new = "".join(out)
elif envon:
    new = text + ("" if text.endswith("\n") or not text else "\n") + "RAVEN_ENABLE_MESHTASTIC: false\n"
else:
    sys.exit(0)
after = yaml.safe_load(new) or {}
want = dict(conf); want[key] = False
if after != want:
    sys.exit("config.yml did not re-parse as expected after the edit; left unchanged")
shutil.copy2(path, f"{path}.bak-{time.strftime('%Y%m%d-%H%M%S')}")
tmp = f"{path}.tmp-{os.getpid()}"
with open(tmp, "w") as f:
    f.write(new)
shutil.copymode(path, tmp)
os.replace(tmp, path)
print("RAVEN_ENABLE_MESHTASTIC: false")
PY
}

# meshtastic_rabbit_off -- rabbitmq_mqtt off and the mqtt.* lines out of
# rabbitmq.conf, together: RabbitMQ will not start on mqtt.* settings without
# the plugin, and the plugin without them listens on every interface. The
# running broker drops the plugin at once (no restart); with the broker down,
# --offline. If neither works, rabbitmq.conf is put back as it was. Plugins
# that need rabbitmq_mqtt (rabbitmq_web_mqtt) go off with it; nothing in Raven
# uses them. 0 when done or nothing to do, 1 on failure (warned).
meshtastic_rabbit_off() {
  local conf="$MESH_ROOT/etc/rabbitmq/rabbitmq.conf" plugins="$MESH_ROOT/etc/rabbitmq/enabled_plugins" bak="" dir="" d
  as_root grep -qsw rabbitmq_mqtt "$plugins" || return 0
  as_root sh -c 'command -v rabbitmq-plugins' >/dev/null 2>&1 || { warn "rabbitmq_mqtt is listed in $plugins but rabbitmq-plugins is not installed; left as it is"; return 1; }
  if as_root grep -qsE '^[[:space:]]*mqtt\.' "$conf"; then
    bak="$conf.bak-$(date +%Y%m%d-%H%M%S)"
    if ! { as_root cp -a "$conf" "$bak" && as_root sed -i '/^[[:space:]]*mqtt\./d' "$conf"; }; then
      as_root cp -a "$bak" "$conf" 2>/dev/null || true
      warn "could not edit $conf, so RabbitMQ's MQTT plugin (Meshtastic) was left on"
      return 1
    fi
  fi
  # shellcheck disable=SC2012  # version-sorted dirs; the paths have no spaces
  for d in $(ls -d "$MESH_ROOT"/usr/lib/rabbitmq/lib/rabbitmq_server-*/plugins 2>/dev/null | sort -rV); do
    if compgen -G "$d/rabbitmq_auth_backend_http-*" >/dev/null; then dir=$d; break; fi
  done
  if as_root env ${dir:+RABBITMQ_PLUGINS_DIR="$dir"} rabbitmq-plugins disable rabbitmq_mqtt >/dev/null 2>&1; then
    fixed "RabbitMQ: switched off the MQTT plugin (Meshtastic is no longer part of Raven)${bak:+; rabbitmq.conf backup $bak}"
  elif as_root env ${dir:+RABBITMQ_PLUGINS_DIR="$dir"} rabbitmq-plugins disable --offline rabbitmq_mqtt; then
    fixed "RabbitMQ: switched off the MQTT plugin, from its next start (the broker is not running)${bak:+; rabbitmq.conf backup $bak}"
  else
    [ -z "$bak" ] || as_root cp -a "$bak" "$conf"
    warn "rabbitmq-plugins could not switch off rabbitmq_mqtt (above); rabbitmq.conf left as it was"
    return 1
  fi
}

# meshtastic_nginx_off -- remove the MQTTS stream (Debian streams-available/
# rabbitmq + its streams-enabled link, EL stream.d/rabbitmq.conf). Only a file
# that proxies to 127.0.0.1:1883 is Raven's; anything else stays. The file is
# first copied to /etc/nginx/raven-backups/<time>/ (outside nginx's include
# globs), then nginx -t: reload on success, put everything back on failure.
meshtastic_nginx_off() {
  local ts bdir f en removed=() links=()
  ts=$(date +%Y%m%d-%H%M%S)
  bdir="$MESH_ROOT/etc/nginx/raven-backups/$ts"
  en="$MESH_ROOT/etc/nginx/streams-enabled/rabbitmq"
  for f in "$MESH_ROOT/etc/nginx/streams-available/rabbitmq" "$MESH_ROOT/etc/nginx/stream.d/rabbitmq.conf"; do
    as_root test -f "$f" || continue
    as_root grep -qs 'proxy_pass[[:space:]]*127\.0\.0\.1:1883' "$f" || continue
    if ! { as_root mkdir -p "$bdir" && as_root cp -a "$f" "$bdir/"; }; then
      warn "could not back up $f; the MQTTS stream was left in place"; return 1
    fi
    case "$f" in */streams-available/*)
      if as_root test -L "$en"; then links+=("$en"); as_root rm -f "$en"; fi ;;
    esac
    as_root rm -f "$f"
    removed+=("$f")
  done
  # A link left pointing at nothing would stop nginx loading its config.
  if as_root test -L "$en" && ! as_root test -e "$en"; then as_root rm -f "$en"; fi
  [ "${#removed[@]}" -gt 0 ] || return 0
  if ! command -v nginx >/dev/null 2>&1 && ! as_root test -x /usr/sbin/nginx; then
    fixed "nginx: removed the MQTTS stream on 8883 (Meshtastic; copy in $bdir)"
    return 0
  fi
  if as_root nginx -t >/dev/null 2>&1; then
    nginx_reload
    fixed "nginx: removed the MQTTS stream on 8883 (Meshtastic; copy in $bdir)"
  else
    as_root nginx -t || true
    for f in "${removed[@]}"; do as_root cp -a "$bdir/$(basename "$f")" "$f"; done
    for f in "${links[@]}"; do as_root ln -sf "$MESH_ROOT/etc/nginx/streams-available/rabbitmq" "$f"; done
    warn "nginx -t failed without the MQTTS stream, so it was put back (nginx is as it was; copy in $bdir)"
    return 1
  fi
}

# meshtastic_firewall_off -- close 8883/tcp, but only when the installers'
# record of the ports Raven opened (RAVEN_FIREWALL_RECORD, as in
# c4raven-server-setup's lib/distro.sh) lists it: a rule an admin added for
# something of their own stays, and so does every rule on a server with no
# record. firewalld or ufw, only when running; the port leaves the record once
# it is shut, so a firewall that is down now is dealt with by a later run.
# RAVEN_OPEN_FIREWALL=false in setup.conf (the admin manages the firewall)
# leaves it alone, as it does the openings.
meshtastic_firewall_off() {
  local rec="${RAVEN_FIREWALL_RECORD:-$MESH_ROOT/var/lib/c4raven-server/firewall-opened}" p=8883/tcp st shut=0 left
  as_root grep -qsi '^RAVEN_OPEN_FIREWALL=false' "$MESH_ROOT/etc/c4raven-server/setup.conf" && return 0
  as_root test -f "$rec" || return 0
  as_root grep -qxF "$p" "$rec" || return 0
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    if ! as_root firewall-cmd --permanent --query-port="$p" >/dev/null 2>&1; then
      shut=1
    elif as_root firewall-cmd --permanent --remove-port="$p" >/dev/null; then
      as_root firewall-cmd --reload >/dev/null || true
      shut=1; fixed "firewall: closed $p (Meshtastic's MQTTS, no longer used)"
    fi
  elif command -v ufw >/dev/null 2>&1; then
    st=$(as_root ufw status 2>/dev/null) || st=""
    case "$st" in
      "Status: active"*)
        if ! grep -qE "^${p}[[:space:]].*ALLOW" <<< "$st"; then
          shut=1
        elif as_root ufw delete allow "$p" >/dev/null; then
          shut=1; fixed "firewall: closed $p (Meshtastic's MQTTS, no longer used)"
        fi
        ;;
    esac
  fi
  [ "$shut" = 1 ] || return 0
  left=$(as_root grep -vxF "$p" "$rec" || true)
  # shellcheck disable=SC2016  # $1 is for the inner sh
  printf '%s' "${left:+$left$'\n'}" | as_root sh -c 'cat > "$1"' sh "$rec" || warn "could not update $rec"
  return 0
}

# meshtastic_retire PYTHON CONFIG OWNER [ENV_FILE] -- all four. Never fails the
# update: a step that fails warns and the next one runs. SKIP_NGINX=1 leaves
# nginx alone.
meshtastic_retire() {
  local out
  if out=$(meshtastic_config_off "$@"); then
    [ -z "$out" ] || fixed "config.yml: $out (Meshtastic was removed in 2.5.29)"
  else
    warn "could not switch Meshtastic off in config.yml (above)"
  fi
  meshtastic_rabbit_off || true
  [ "${SKIP_NGINX:-0}" = 1 ] || meshtastic_nginx_off || true
  meshtastic_firewall_off || true
  return 0
}

# ---- database -------------------------------------------------------------------
# flask_cmd OWNER VENV DATA_DIR WORKDIR ARGS...  -- the app's own CLI (create_app
# in CLI mode reads config.yml for the database URI).
flask_cmd() {
  local owner=$1 venv=$2 data=$3 wd=$4; shift 4
  as_user_sh "$owner" "cd $(printf '%q' "$wd") && FLASK_APP=raven.app RAVEN_DATA_FOLDER=$(printf '%q' "$data") $(printf '%q' "$venv/bin/flask") $(printf '%q ' "$@")"
}

migrations_dir() {
  as_user "$1" "$2/bin/python" -c 'import os, raven; print(os.path.join(os.path.dirname(os.path.realpath(raven.__file__)), "migrations"))' 2>/dev/null | tail -1
}

# db_revisions OWNER VENV DATA WORKDIR current|heads -> sorted revision ids
db_revisions() {
  local mig
  mig=$(migrations_dir "$1" "$2")
  flask_cmd "$1" "$2" "$3" "$4" db "$5" -d "$mig" 2>/dev/null | grep -oE '^[0-9a-f]{12}\b' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# db_migrate OWNER VENV DATA WORKDIR  -- upgrade to head, then prove it.
db_migrate() {
  local owner=$1 venv=$2 data=$3 wd=$4 mig before after heads
  mig=$(migrations_dir "$owner" "$venv")
  [ -n "$mig" ] || { warn "could not locate the migrations directory in $venv"; return 1; }
  before=$(db_revisions "$owner" "$venv" "$data" "$wd" current)
  heads=$(db_revisions "$owner" "$venv" "$data" "$wd" heads)
  echo "    database at: ${before:-<empty>}; code head: ${heads:-?}"
  if [ -n "$before" ] && [ "$before" = "$heads" ]; then
    ok "database schema already at head ($heads)"
    return 0
  fi
  if ! flask_cmd "$owner" "$venv" "$data" "$wd" db upgrade -d "$mig"; then
    warn "flask db upgrade failed (output above)"
    return 1
  fi
  after=$(db_revisions "$owner" "$venv" "$data" "$wd" current)
  if [ -n "$after" ] && [ "$after" = "$heads" ]; then
    fixed "database migrated ${before:-<empty>} -> $after (head)"
  else
    warn "after upgrading, the database is at '${after:-?}' but the code's head is '${heads:-?}'"
    return 1
  fi
}

# pg_uri: SQLAlchemy URI -> libpq URI
pg_uri() { printf '%s' "${1/postgresql+psycopg:\/\//postgresql://}"; }

# Health check: 200 from URL within TRIES*2 seconds.
wait_healthy() {
  local url=$1 tries=${2:-45} i code
  for i in $(seq 1 "$tries"); do
    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true)
    [ "$code" = 200 ] && return 0
    sleep 2
  done
  return 1
}

# ---- Federation Hub ---------------------------------------------------------------
# fedhub_skip_requested -- 0 when the environment says "no Federation Hub",
# with the same precedence as c4raven-server-setup's ih_fedhub_skip_requested
# (install.sh): RAVEN_FEDHUB_SKIP=1; else RAVEN_FEDHUB_ARTIFACT set but empty
# (a non-empty one means "install this"); else, with RAVEN_FEDHUB_ARTIFACT
# unset, the legacy RAVEN_FEDHUB_DEB set but empty.
fedhub_skip_requested() {
  [ "${RAVEN_FEDHUB_SKIP:-0}" = 1 ] && return 0
  if [ -n "${RAVEN_FEDHUB_ARTIFACT+x}" ]; then
    [ -z "$RAVEN_FEDHUB_ARTIFACT" ]
    return
  fi
  [ -n "${RAVEN_FEDHUB_DEB+x}" ] && [ -z "$RAVEN_FEDHUB_DEB" ]
}

# fedhub_section LAYOUT -- the last step of update.sh and finish-install.sh:
# `install-fedhub.sh --check`, then install (asking, on a terminal) when it
# is missing, or reconnect Raven when it isn't connected. Never fails the
# caller: a Federation Hub problem is a warning with the command to retry.
# On the legacy layout it only reports; that box's working Federation Hub
# setup is not rewritten automatically. Callers export RAVEN_USER,
# RAVEN_HOME, RAVEN_DATA_DIR and RAVEN_VENV first. fedhub_skip_requested
# (below) skips it.
#
# Runs once per run: it exports RAVEN_FEDHUB_SECTION_DONE=1, and returns at
# once when that is already set -- update.sh sets it after running
# finish-install.sh (whose last step is this section), so a half-finished
# install is not asked about Federation Hub twice.
fedhub_section() {
  local layout=${1:-raven} script="${FEDHUB_SCRIPT:-$HERE/install-fedhub.sh}" rc=0 rc2=0 out declined
  local pkg=".deb" pkg_file="takserver-fed-hub_<ver>_all.deb"
  # Rocky/Alma/RHEL get TAK.gov's .rpm; the .deb can't be installed there.
  [ "$DISTRO_FAMILY" = rhel ] && pkg=".rpm" pkg_file="takserver-fed-hub-<ver>.noarch.rpm"
  [ "${RAVEN_FEDHUB_SECTION_DONE:-0}" = 1 ] && return 0
  export RAVEN_FEDHUB_SECTION_DONE=1
  fedhub_skip_requested && return 0
  log "Federation Hub"
  if [ ! -f "$script" ]; then warn "$script is missing; Federation Hub not checked"; return 0; fi
  out=$(bash "$script" --check 2>&1) || rc=$?
  [ -n "$out" ] && printf '    %s\n' "$out"
  case "$out" in *"needs a CPU with AVX"*) warn "Federation Hub's database can't run on this CPU (details above); Raven itself is fine" ;; esac
  case "$rc" in
    0) ok "Federation Hub installed and Raven connected to it" ;;
    2) ;;
    3)
      declined=$(as_root sed -n 's/^RAVEN_FEDHUB_DECLINED=//p' "$RAVEN_HOME/.install-answers" 2>/dev/null | tail -n 1 || true)
      if [ "$layout" = legacy ]; then
        warn "Federation Hub is not installed (legacy layout: not installed automatically). To install it: $script --artifact /path/to/$pkg_file"
      elif [ "$declined" = 1 ]; then
        ok "Federation Hub not installed (you answered 'never'; to install it: $script --artifact PATH)"
      elif { : < "${FEDHUB_TTY:-/dev/tty}"; } 2>/dev/null; then
        echo "    Federation Hub isn't installed. If you have downloaded it from tak.gov, it can be installed now."
        bash "$script" || rc2=$?
        case "$rc2" in
          0) fixed "installed Federation Hub and connected Raven to it" ;;
          2) ok "Federation Hub skipped" ;;
          *) warn "Federation Hub install failed (exit $rc2; output above). Raven itself is fine. Retry with: $script --artifact /path/to/the/release" ;;
        esac
      else
        warn "Federation Hub is not installed. Download it from tak.gov (the $pkg, or the Docker .zip), then run: $script --artifact /path/to/the/file"
      fi ;;
    4)
      if [ "$layout" = legacy ]; then
        warn "Federation Hub is installed but Raven's settings don't match it (above). Legacy layout: nothing was changed. Check the RAVEN_FEDHUB_* settings in ${RAVEN_DATA_DIR:-config.yml}/config.yml and that $(id -un) can read the certificates they name (README.md 'Federation Hub')."
      else
        bash "$script" --yes || rc2=$?
        if [ "$rc2" = 0 ]; then fixed "reconnected Raven to Federation Hub"
        else warn "reconnecting Raven to Federation Hub failed (exit $rc2; output above). Retry with: $script --yes"; fi
      fi ;;
    *) warn "could not check Federation Hub (exit $rc). Run: $script --check" ;;
  esac
  return 0
}

print_summary() {
  local x
  if [ "${#SUMMARY_FIXED[@]}" -gt 0 ]; then
    echo "Changed:"
    for x in "${SUMMARY_FIXED[@]}"; do echo "  - $x"; done
  else
    echo "Changed: nothing (everything was already up to date)"
  fi
  if [ "${#SUMMARY_WARN[@]}" -gt 0 ]; then
    echo "Warnings:"
    for x in "${SUMMARY_WARN[@]}"; do echo "  - $x"; done
  fi
  if [ "${#MANUAL_RESTARTS[@]}" -gt 0 ]; then
    echo "No systemd here, so restart these yourself (or restart the container):"
    printf '  %s\n' "$(printf '%s\n' "${MANUAL_RESTARTS[@]}" | sort -u | tr '\n' ' ')"
  fi
}
