# Federation Hub from TAK.gov's takserver-fed-hub-<ver>.noarch.rpm (Rocky,
# Alma, RHEL 9): the same files as the .deb (/opt/tak/federation-hub, the tak
# user, the scripts and configure.sh), so it reuses lib/fedhub_deb.sh for
# everything that is not about the package manager: MongoDB's version guard,
# login and auth, the kernel and CPU checks (MongoDB 4.4 in a podman container
# without AVX), the unit, the UI port fix, authorising the admin and starting
# the hub. Here: MongoDB's yum repository (key pinned like the apt one),
# Java, the package itself through dnf, and SELinux labels.
# Sourced by install-fedhub.sh after lib/fedhub.sh and lib/fedhub_deb.sh.
# shellcheck shell=bash
# shellcheck disable=SC2034,SC2015  # FH_* state is shared with fedhub*.sh; A && B || die is intended

RPM_GPG_DIR="${RPM_GPG_DIR:-/etc/pki/rpm-gpg}"

# Installed version (VERSION-RELEASE, e.g. 5.8-RELEASE104: the same form as
# the .deb's), empty when it isn't installed (rpm -q then prints "package
# ... is not installed" on stdout and fails).
fh_rpm_installed_version() {
  local v
  command -v rpm >/dev/null 2>&1 || return 0
  v=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$FEDHUB_PKG" 2>/dev/null) || return 0
  printf '%s' "$v"
}

# fh_rpm_field FILE TAG -- a header field of the rpm FILE (NAME, VERSION, ...).
# NOKEY warnings (TAK.gov's signing key is not imported) go to stderr.
fh_rpm_field() {
  rpm -qp --qf "%{$2}" "$1" 2>/dev/null || true
}
fh_rpm_file_version() {
  local v r
  v=$(fh_rpm_field "$1" VERSION); r=$(fh_rpm_field "$1" RELEASE)
  if [ -n "$v" ]; then printf '%s-%s' "$v" "$r"; fi
}

# fh_ver_older A B -- 0 if version A sorts before B (sort -V, as the release
# files are compared).
fh_ver_older() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}

# fh_rpm_preflight [RPM] -- what would make the install fail halfway, before
# anything is installed: the rpm itself, MongoDB for this machine, and a
# downgrade (dnf install of an older file changes nothing).
fh_rpm_preflight() {
  local rpm=${1:-} abs name want have
  command -v rpm >/dev/null 2>&1 || die "rpm is missing; this is not a Rocky/Alma/RHEL system the .rpm can be installed on."
  if [ -n "$rpm" ]; then
    abs=$(readlink -f "$rpm")
    name=$(fh_rpm_field "$abs" NAME)
    [ "$name" = "$FEDHUB_PKG" ] || die "$abs is not the $FEDHUB_PKG package (Name: ${name:-unreadable})."
    want=$(fh_rpm_file_version "$abs"); have=$(fh_rpm_installed_version)
    if [ -n "$have" ] && fh_ver_older "$want" "$have"; then
      die "$abs is $FEDHUB_PKG $want, older than the installed $have; nothing was changed. To go back to it anyway: sudo dnf downgrade $(fh_q "$abs"), then re-run $FH_SELF."
    fi
  fi
  FH_MONGO44=0
  if fh_mongo44_wanted; then FH_MONGO44=1
  else command -v "$FEDHUB_MONGOD_BIN" >/dev/null 2>&1 || { fh_deb_mongo_arch_ok; fh_deb_mongo_version_guard; }; fi
}

# fh_yum_repo_is_mongo FILE -- 0 if the yum repo FILE has a section dnf uses
# that is a MongoDB repository: a baseurl/mirrorlist on repo.mongodb.org, or
# any section in a file named mongodb-org* (TAK's own scripts/db/mongodb-org.repo
# copied there). Sections with enabled=0 do not count; nor do comments.
fh_yum_repo_is_mongo() {
  local byname=0
  case "${1##*/}" in mongodb-org*) byname=1 ;; esac
  as_root cat "$1" 2>/dev/null | awk -v byname="$byname" '
    function done_sec() { if (sec && mongo && en) found = 1 }
    /^[[:space:]]*\[/ { done_sec(); sec = 1; mongo = byname; en = 1; next }
    /^[[:space:]]*(baseurl|mirrorlist|metalink)[[:space:]]*=/ && /repo\.mongodb\.org/ { mongo = 1 }
    /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*(0|[Ff]alse|[Nn]o)[[:space:]]*$/ { en = 0 }
    END { done_sec(); exit found ? 0 : 1 }'
}

# fh_rpm_mongod -- MongoDB from its yum repository. The signing key is
# downloaded once, checked against the same pinned fingerprints as the apt
# one (fh_mongo_key_fpr), and kept in RPM_GPG_DIR; the .repo points dnf at
# that file (gpgkey=file://), so dnf never fetches a key itself.
fh_rpm_mongod() {
  local repo ver suite rel arch key file tmp f got
  if command -v "$FEDHUB_MONGOD_BIN" >/dev/null 2>&1; then
    ok "mongod present"
  else
    repo=${FH_MONGO_REPO:-$(fh_mongo_repo)}; ver=${repo%%$'\t'*}; suite=${repo#*$'\t'}
    rel=${suite#* }; rel=${rel%% *}; arch=${suite##* }
    key="$RPM_GPG_DIR/RPM-GPG-KEY-mongodb-server-$ver"
    file="$YUM_REPOS_DIR/mongodb-org-$ver.repo"
    # The offline bundle (install-el9.sh) installs MongoDB from its own
    # folder first. Without it, there is nothing to fetch the key or the
    # packages from: say so, and write no internet repository.
    if [ "${RAVEN_OFFLINE_INSTALL:-0}" = 1 ]; then
      die "MongoDB is not installed, and this is an offline install (no internet to get MongoDB $ver from). Run the Federation Hub bundle's install-el9.sh, which installs it from the bundle. Nothing was installed."
    fi
    # The database needs this version: another MongoDB repository (left by
    # the removed package, or TAK's 6.0 mongodb-org.repo copied there) would
    # make dnf install its version instead.
    if [ -n "$FH_MONGO_KEEP" ]; then
      for f in "$YUM_REPOS_DIR"/*.repo; do
        [ -e "$f" ] && [ "$f" != "$file" ] || continue
        fh_yum_repo_is_mongo "$f" || continue
        die "the database needs MongoDB $FH_MONGO_KEEP, but $f is another MongoDB repository, and dnf could install that version instead. Remove it (sudo rm $f) and re-run. Nothing was installed."
      done
    fi
    command -v gpg >/dev/null 2>&1 || pkg_install gnupg2 || die "could not install gnupg2 (to check MongoDB's signing key)"
    if ! as_root test -s "$key"; then
      tmp=$(mktemp)
      retry curl -fsSL "https://pgp.mongodb.com/server-$ver.asc" -o "$tmp" || { rm -f "$tmp"; die "could not download MongoDB's signing key (network?)"; }
      if ! fh_mongo_key_check "$ver" "$tmp"; then
        rm -f "$tmp"
        [ -n "$(fh_mongo_key_fpr "$ver")" ] \
          || die "there is no pinned fingerprint for MongoDB $ver's signing key here, so it can't be checked; nothing was installed. Install MongoDB $ver yourself (https://www.mongodb.com/docs/manual/installation/) and re-run."
        die "MongoDB's signing key from https://pgp.mongodb.com/server-$ver.asc is not the one expected (it holds ${FH_KEY_FPR:-no readable key}, not exactly $(fh_mongo_key_fpr "$ver")); nothing was installed."
      fi
      fh_install_file 644 "$FH_ROOT_OWNER" "$key" < "$tmp" || true
      rm -f "$tmp"
    fi
    fh_deb_mongo_arch_ok
    printf '%s\n' \
      "# Written by c4raven-updater's install-fedhub.sh for Federation Hub." \
      "[mongodb-org-$ver]" \
      "name=MongoDB $ver" \
      "baseurl=https://repo.mongodb.org/yum/redhat/$rel/$arch/" \
      "gpgcheck=1" \
      "enabled=1" \
      "gpgkey=file://$key" \
      | fh_install_file 644 "$FH_ROOT_OWNER" "$file" && fixed "added the MongoDB $ver yum repository (redhat/$rel, $arch)"
    pkg_install mongodb-org || die "installing mongodb-org failed (output above). $(fh_mongo_cpu_note)"
    got=$("$FEDHUB_MONGOD_BIN" --version 2>/dev/null | sed -nE 's/^db version v([0-9]+\.[0-9]+).*/\1/p' | head -n 1 || true)
    if [ -n "$FH_MONGO_KEEP" ] && [ -n "$got" ] && [ "$got" != "$FH_MONGO_KEEP" ]; then
      die "dnf installed MongoDB $got, but the database in $(fh_old_db_dir) needs MongoDB $FH_MONGO_KEEP; mongod was not started. Remove it (sudo dnf remove 'mongodb-org*'), check the MongoDB repositories in $YUM_REPOS_DIR, and re-run."
    fi
    fixed "installed MongoDB ${got:-$ver}"
  fi
  fh_deb_mongod_start
}

# Java 17 (21 runs Federation Hub too). The rpm may name its own Java in its
# requirements; dnf then adds that as well.
fh_rpm_java() {
  if [ "$(fh_java_major)" -ge 17 ] 2>/dev/null; then
    ok "Java $(fh_java_major) present"
  else
    pkg_install java-17-openjdk-headless || pkg_install java-21-openjdk-headless || die "could not install Java 17+ (java-17-openjdk-headless)"
    fixed "installed Java $(fh_java_major)"
  fi
}

fh_rpm_prereqs() {
  log "MongoDB and Java"
  if [ "$FH_MONGO44" = 1 ]; then
    fh_mongo44_notice "$(fh_old_db_dir)"
    fh_engine
  else
    fh_rpm_mongod
  fi
  fh_rpm_java
}

# fh_rpm_package [RPM] -- install (or upgrade to) RPM unless that version is
# installed. dnf installs a newer local rpm over an older one; an older one
# was refused by fh_rpm_preflight, and whatever dnf did is checked after.
fh_rpm_package() {
  local rpm=${1:-} want have now abs
  log "Federation Hub package"
  have=$(fh_rpm_installed_version)
  if [ -z "$rpm" ]; then
    [ -n "$have" ] || die "the $FEDHUB_PKG package is not installed and no .rpm was given (--artifact)."
    ok "$FEDHUB_PKG $have installed"
  else
    abs=$(readlink -f "$rpm")
    want=$(fh_rpm_file_version "$abs")
    if [ "$have" = "$want" ]; then
      ok "$FEDHUB_PKG $have already installed"
    else
      # One argv word, absolute: dnf treats it as a file, spaces and all.
      pkg_install "$abs" || die "dnf install of $abs failed (output above)."
      now=$(fh_rpm_installed_version)
      [ "$now" = "$want" ] || die "dnf did not install $FEDHUB_PKG $want from $abs (installed now: ${now:-nothing}); see the output above."
      fixed "installed $FEDHUB_PKG $want${have:+ (was $have)}"
      FH_CHANGED=1
    fi
  fi
  FH_VERSION=$(fh_rpm_installed_version)
  as_root test -d "$FEDHUB_ROOT/certs" || die "$FEDHUB_ROOT/certs is missing after installing $FEDHUB_PKG."
  id "$FEDHUB_TAK_USER" >/dev/null 2>&1 || die "the package did not create the '$FEDHUB_TAK_USER' user."
}

# fh_rpm_selinux -- with SELinux on: the files written here get their
# default labels (fh_install_file creates them in place, so they should have
# them already; restorecon makes sure), and the database folder keeps
# mongod_var_lib_t. configure.sh moves MongoDB's dbPath to /var/lib/mongodb
# (the rpm's default is /var/lib/mongo) and labels it with chcon, which a
# relabel undoes; a persistent rule is added when the policy has none.
# The package's apply-selinux.sh is not needed: its module lets init scripts
# su, and federation-hub.service runs as the tak user directly.
# RAVEN_SELINUX_FIXUP=false leaves the labels alone (as fix_log_label does).
fh_rpm_selinux() {
  local f dir
  command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled || return 0
  [ "${RAVEN_SELINUX_FIXUP:-true}" != false ] || return 0
  for f in "$SYSTEMD_DIR/federation-hub.service" "$SYSTEMD_DIR/mongod.service.d" \
           "$YUM_REPOS_DIR"/mongodb-org-*.repo "$RPM_GPG_DIR"/RPM-GPG-KEY-mongodb-server-*; do
    if as_root test -e "$f"; then as_root restorecon -R "$f" 2>/dev/null || true; fi
  done
  [ "$FH_MONGO44" = 1 ] && return 0
  dir=$(fh_old_db_dir)
  as_root test -d "$dir" || return 0
  case "$(matchpathcon -n "$dir" 2>/dev/null)" in
    *:mongod_var_lib_t:*) ;;
    *)
      if as_root semanage fcontext -a -t mongod_var_lib_t "$dir(/.*)?" 2>/dev/null \
         || as_root semanage fcontext -m -t mongod_var_lib_t "$dir(/.*)?" 2>/dev/null; then
        fixed "SELinux: $dir is labelled mongod_var_lib_t for good (configure.sh's chcon would not survive a relabel)"
      else
        warn "SELinux: could not add a rule labelling $dir mongod_var_lib_t (semanage, from policycoreutils-python-utils, missing?); a full relabel would stop mongod opening it"
        return 0
      fi ;;
  esac
  as_root restorecon -R "$dir" 2>/dev/null || true
}

# fh_rpm_install [RPM]
fh_rpm_install() {
  fh_set_context rpm
  fh_rpm_preflight "${1:-}"
  fh_rpm_prereqs
  fh_rpm_package "${1:-}"
  fh_hub_java
  fh_deb_mongo_auth
  fh_certs
  log "Federation Hub configuration"
  fh_configure_ymls
  as_root chown "$FEDHUB_TAK_USER:" "$FH_BROKER_YML" "$FH_UI_YML"
  fh_deb_ui_port_fix
  fh_deb_unit
  fh_rpm_selinux
  fh_deb_authorize
  fh_deb_start
}

# fh_rpm_installed -- what --check calls "installed" (see fh_deb_installed).
fh_rpm_installed() {
  fh_set_context rpm
  [ -n "$(fh_rpm_installed_version)" ] || as_root test -f "$FEDHUB_ROOT/jars/federation-hub-broker.jar" || return 1
  fh_native_ready
}
