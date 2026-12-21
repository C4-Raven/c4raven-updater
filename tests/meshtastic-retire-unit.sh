#!/usr/bin/env bash
# Tests for lib/common.sh's meshtastic_retire (Meshtastic was removed in
# 2.5.29): config.yml, RabbitMQ's MQTT plugin and its mqtt.* lines, the nginx
# MQTTS stream on 8883, and 8883/tcp in the firewall, each only when present.
#
#   bash tests/meshtastic-retire-unit.sh
#
# No root, no network: /etc and /var/lib are re-rooted under a temp folder
# (MESH_ROOT), and sudo, rabbitmq-plugins, nginx, systemctl, firewall-cmd and
# ufw are stubs on PATH that only record their calls.
# Single-quoted printf formats and bash -c snippets are literal on purpose.
# shellcheck disable=SC2016
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/mesh-retire.XXXXXX")
trap 'rm -rf "$T"' EXIT
S="$T/shims"
mkdir -p "$S"
printf '#!/bin/sh\n# test stub: never escalates\n"$@"\n' > "$S/sudo"
# Each stub logs "NAME ARGS" and fails while $T/fail-NAME exists.
for c in rabbitmq-plugins nginx; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n[ ! -e "%s/fail-%s" ]\n' "$c" "$T" "$T" "$c" > "$S/$c"
done
# systemctl: firewalld is "running" while $T/firewalld exists; nginx always is.
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls"\ncase "$*" in *firewalld*) [ -e "%s/firewalld" ] ;; *) exit 0 ;; esac\n' "$T" "$T" > "$S/systemctl"
# firewall-cmd and ufw keep their open ports in $T/fw-ports.
printf '#!/bin/sh\necho "firewall-cmd $*" >> "%s/calls"\nfor a in "$@"; do case "$a" in\n  --query-port=*) grep -qxF "${a#--query-port=}" "%s/fw-ports"; exit $? ;;\n  --remove-port=*) grep -vxF "${a#--remove-port=}" "%s/fw-ports" > "%s/fw.new"; mv "%s/fw.new" "%s/fw-ports" ;;\nesac; done\nexit 0\n' \
  "$T" "$T" "$T" "$T" "$T" "$T" > "$S/firewall-cmd"
printf '#!/bin/sh\necho "ufw $*" >> "%s/calls"\ncase "$1" in\n  status) [ -e "%s/ufw-on" ] || { echo "Status: inactive"; exit 0; }; echo "Status: active"; echo; sed "s/$/                   ALLOW       Anywhere/" "%s/fw-ports"; exit 0 ;;\n  delete) grep -vxF "$3" "%s/fw-ports" > "%s/fw.new"; mv "%s/fw.new" "%s/fw-ports" ;;\nesac\nexit 0\n' \
  "$T" "$T" "$T" "$T" "$T" "$T" "$T" > "$S/ufw"
chmod +x "$S"/*
export PATH="$S:$PATH" NO_COLOR=1 RAVEN_HOME="$T/raven"
for c in sudo rabbitmq-plugins nginx systemctl firewall-cmd ufw; do
  [ "$(command -v "$c")" = "$S/$c" ] || { echo "$c is not the stub; refusing to run"; exit 1; }
done
mkdir -p "$RAVEN_HOME"

# shellcheck source=../lib/common.sh
. "$REPO/lib/common.sh"
MESH_ROOT="$T/root"
HAS_SYSTEMD=1   # read by nginx_reload in lib/common.sh
export HAS_SYSTEMD
unset RAVEN_FIREWALL_RECORD
ME=$(id -un)

PASS=0; FAIL=0
ok_()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail_() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local d=$1; shift; if "$@"; then ok_ "$d"; else fail_ "$d"; fi; }
not() { ! "$@"; }
has() { grep -qF -- "$2" <<< "$1"; }
calls() { cat "$T/calls" 2>/dev/null; }

# An install from before 2.5.29 with Meshtastic on everywhere.
old_install() {
  rm -rf "$MESH_ROOT" "$T"/fail-* "$T/firewalld" "$T/ufw-on" "$T/cfg"
  : > "$T/calls"
  mkdir -p "$MESH_ROOT/etc/rabbitmq" "$MESH_ROOT/etc/nginx/streams-available" "$MESH_ROOT/etc/nginx/streams-enabled" \
           "$MESH_ROOT/var/lib/c4raven-server" "$T/cfg"
  echo '[rabbitmq_mqtt,rabbitmq_auth_backend_http].' > "$MESH_ROOT/etc/rabbitmq/enabled_plugins"
  printf '# mine\nlisteners.tcp.default = 127.0.0.1:5672\nmqtt.listeners.tcp.default = 127.0.0.1:1883\nauth_backends.2 = http\n' \
    > "$MESH_ROOT/etc/rabbitmq/rabbitmq.conf"
  printf 'server {\n    listen     8883 ssl;\n    proxy_pass 127.0.0.1:1883;\n}\n' > "$MESH_ROOT/etc/nginx/streams-available/rabbitmq"
  ln -s "$MESH_ROOT/etc/nginx/streams-available/rabbitmq" "$MESH_ROOT/etc/nginx/streams-enabled/rabbitmq"
  printf '# a comment\nA: 1\nRAVEN_ENABLE_MESHTASTIC: true\nB: two\n' > "$T/cfg/config.yml"
  printf '443/tcp\n8883/tcp\n' > "$MESH_ROOT/var/lib/c4raven-server/firewall-opened"
  printf '443/tcp\n8883/tcp\n' > "$T/fw-ports"
}
retire() { meshtastic_retire python3 "$T/cfg/config.yml" "$ME" "${1:-}" > "$T/out" 2>&1; }
cfgval() { python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1])).get("RAVEN_ENABLE_MESHTASTIC"))' "$T/cfg/config.yml"; }

echo "== an install from before 2.5.29 (firewalld)"
old_install; touch "$T/firewalld"
retire
check "config.yml: Meshtastic off" test "$(cfgval)" = False
check "  ... comments and other keys kept" grep -q '^# a comment$' "$T/cfg/config.yml"
check "  ... a backup next to it" bash -c "ls '$T/cfg' | grep -q '^config.yml.bak-'"
check "rabbitmq.conf: no mqtt.* line" not grep -q '^mqtt\.' "$MESH_ROOT/etc/rabbitmq/rabbitmq.conf"
check "  ... the rest kept" grep -q '^auth_backends.2 = http$' "$MESH_ROOT/etc/rabbitmq/rabbitmq.conf"
check "  ... a backup next to it" bash -c "ls '$MESH_ROOT/etc/rabbitmq' | grep -q '^rabbitmq.conf.bak-'"
check "the plugin is switched off in the running broker" has "$(calls)" "rabbitmq-plugins disable rabbitmq_mqtt"
check "  ... not --offline" not has "$(calls)" "disable --offline"
check "the MQTTS stream is removed" not test -e "$MESH_ROOT/etc/nginx/streams-available/rabbitmq"
check "  ... and its link" not test -L "$MESH_ROOT/etc/nginx/streams-enabled/rabbitmq"
check "  ... a copy in raven-backups" bash -c "ls '$MESH_ROOT'/etc/nginx/raven-backups/*/rabbitmq >/dev/null"
check "  ... nginx -t, then reload" bash -c "grep -q '^nginx -t' '$T/calls' && grep -q '^systemctl reload nginx' '$T/calls'"
check "8883/tcp closed in firewalld" has "$(calls)" "firewall-cmd --permanent --remove-port=8883/tcp"
check "  ... and taken off the record" test "$(cat "$MESH_ROOT/var/lib/c4raven-server/firewall-opened")" = 443/tcp
check "  ... 443 stays open" grep -qx 443/tcp "$T/fw-ports"
check "the summary says what changed" bash -c "[ \$(grep -c 'fixed:' '$T/out') -eq 4 ]"

echo "== a second run"
echo '[rabbitmq_auth_backend_http].' > "$MESH_ROOT/etc/rabbitmq/enabled_plugins"
: > "$T/calls"; cp "$T/cfg/config.yml" "$T/cfg.before"
retire
check "changes nothing" not grep -q 'fixed:' "$T/out"
check "  ... runs no rabbitmq-plugins, nginx or firewall-cmd" bash -c "! grep -qE '^(rabbitmq-plugins|nginx|firewall-cmd)' '$T/calls'"
check "  ... config.yml untouched" cmp -s "$T/cfg/config.yml" "$T/cfg.before"

echo "== the broker is down"
old_install
printf '#!/bin/sh\necho "rabbitmq-plugins $*" >> "%s/calls"\ncase " $* " in *" --offline "*) exit 0 ;; *) exit 1 ;; esac\n' "$T" > "$S/rabbitmq-plugins"
retire
check "the plugin is switched off --offline" has "$(calls)" "rabbitmq-plugins disable --offline rabbitmq_mqtt"
check "  ... rabbitmq.conf has no mqtt.* line" not grep -q '^mqtt\.' "$MESH_ROOT/etc/rabbitmq/rabbitmq.conf"
printf '#!/bin/sh\necho "rabbitmq-plugins $*" >> "%s/calls"\nexit 1\n' "$T" > "$S/rabbitmq-plugins"
old_install
retire
check "rabbitmq-plugins fails both ways: a warning" grep -q 'warn:.*rabbitmq_mqtt' "$T/out"
check "  ... rabbitmq.conf keeps its mqtt.* line (the plugin is still on)" grep -q '^mqtt\.listeners' "$MESH_ROOT/etc/rabbitmq/rabbitmq.conf"
check "  ... the other steps still ran" not test -e "$MESH_ROOT/etc/nginx/streams-available/rabbitmq"
printf '#!/bin/sh\necho "rabbitmq-plugins $*" >> "%s/calls"\n[ ! -e "%s/fail-rabbitmq-plugins" ]\n' "$T" "$T" > "$S/rabbitmq-plugins"

echo "== nginx rejects the result"
old_install; touch "$T/fail-nginx"
retire
check "a warning" grep -q 'warn:.*MQTTS stream' "$T/out"
check "  ... the stream is put back" test -f "$MESH_ROOT/etc/nginx/streams-available/rabbitmq"
check "  ... with its link" test -L "$MESH_ROOT/etc/nginx/streams-enabled/rabbitmq"
check "  ... nginx not reloaded" not grep -q '^systemctl reload nginx' "$T/calls"

echo "== files that are not Raven's"
old_install
echo 'server { listen 9999; proxy_pass 10.1.2.3:1883; }' > "$MESH_ROOT/etc/nginx/streams-available/rabbitmq"
rm -f "$MESH_ROOT/etc/nginx/streams-enabled/rabbitmq"
mkdir -p "$MESH_ROOT/etc/nginx/stream.d"
printf 'server {\n    listen 8883 ssl;\n    proxy_pass 127.0.0.1:1883;\n}\n' > "$MESH_ROOT/etc/nginx/stream.d/rabbitmq.conf"
SKIP_NGINX=1 retire
check "SKIP_NGINX=1: nginx left alone" test -f "$MESH_ROOT/etc/nginx/stream.d/rabbitmq.conf"
retire
check "an EL stream.d/rabbitmq.conf is removed" not test -e "$MESH_ROOT/etc/nginx/stream.d/rabbitmq.conf"
check "a stream that does not proxy to 127.0.0.1:1883 stays" test -f "$MESH_ROOT/etc/nginx/streams-available/rabbitmq"

echo "== the firewall"
old_install; touch "$T/ufw-on"
retire
check "ufw: 8883/tcp deleted" has "$(calls)" "ufw delete allow 8883/tcp"
check "  ... and taken off the record" test "$(cat "$MESH_ROOT/var/lib/c4raven-server/firewall-opened")" = 443/tcp
old_install; touch "$T/firewalld"
echo 443/tcp > "$MESH_ROOT/var/lib/c4raven-server/firewall-opened"
retire
check "not in the record (an admin's rule): left open" not has "$(calls)" "--remove-port"
old_install; touch "$T/firewalld"
rm -f "$MESH_ROOT/var/lib/c4raven-server/firewall-opened"
retire
check "no record at all: nothing closed" not has "$(calls)" "--remove-port"
old_install; touch "$T/firewalld"
mkdir -p "$MESH_ROOT/etc/c4raven-server"; echo RAVEN_OPEN_FIREWALL=false > "$MESH_ROOT/etc/c4raven-server/setup.conf"
retire
check "RAVEN_OPEN_FIREWALL=false in setup.conf: nothing closed" not has "$(calls)" "--remove-port"
old_install
retire
check "no firewall running: nothing closed" bash -c "! grep -qE 'remove-port|ufw delete' '$T/calls'"
check "  ... and 8883 stays in the record for a later run" grep -qx 8883/tcp "$MESH_ROOT/var/lib/c4raven-server/firewall-opened"

echo "== config.yml"
old_install
printf 'A: 1\n' > "$T/cfg/config.yml"
printf 'RAVEN_ENABLE_MESHTASTIC=true\n' > "$T/env"
retire "$T/env"
check "not in config.yml but on in the env file: off in config.yml" test "$(cfgval)" = False
old_install
printf 'A: 1\nRAVEN_ENABLE_MESHTASTIC: false\n' > "$T/cfg/config.yml"; cp "$T/cfg/config.yml" "$T/cfg.before"
retire
check "already off: config.yml untouched" cmp -s "$T/cfg/config.yml" "$T/cfg.before"
printf 'A: 1\n' > "$T/cfg/config.yml"; cp "$T/cfg/config.yml" "$T/cfg.before"
retire
check "no key and no env file: config.yml untouched (no key added)" cmp -s "$T/cfg/config.yml" "$T/cfg.before"

echo "== wiring"
check "update.sh runs it on the main path" grep -q '^meshtastic_retire "$PYTHON" "$RAVEN_DATA_DIR/config.yml" "$APP_OWNER" "$MESH_ENV"$' "$REPO/update.sh"
check "  ... and on an offline install" grep -q '    meshtastic_retire "$PYTHON" "$RAVEN_DATA_DIR/config.yml" "$APP_OWNER" "$RAVEN_HOME/.raven-secrets.env"' "$REPO/update.sh"
check "  ... before the restart" bash -c "[ \$(grep -n '^meshtastic_retire' '$REPO/update.sh' | cut -d: -f1) -lt \$(grep -n '^svc restart' '$REPO/update.sh' | cut -d: -f1) ]"
check "finish-install.sh switches the plugin off before writing rabbitmq.conf" \
  bash -c "[ \$(grep -n '^meshtastic_rabbit_off' '$REPO/finish-install.sh' | cut -d: -f1) -lt \$(grep -n 'install -m 644 \"\$want\" /etc/rabbitmq/rabbitmq.conf' '$REPO/finish-install.sh' | cut -d: -f1) ]"
check "finish-install.sh enables no rabbitmq_mqtt and writes no mqtt.* line" \
  bash -c "! grep -v '^[[:space:]]*#' '$REPO/finish-install.sh' | grep -qE 'enable.*rabbitmq_mqtt|^mqtt\.'"
check "finish-install.sh opens no 8883" bash -c "! grep 'firewall_open' -A1 '$REPO/finish-install.sh' | grep -q 8883"

echo
echo "meshtastic-retire: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
