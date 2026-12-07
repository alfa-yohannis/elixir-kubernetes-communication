#!/usr/bin/env bash
# Checks both machines before the install. Run on the laptop, no sudo, once the Envy is idle. Read-only
# except for one file per machine: the first run saves the kernel settings that teardown.sh restores
# (~/grace-mh/before.txt on each machine; later runs keep the first copy). It starts nothing on the Envy.
#   bash preflight.sh
set -uo pipefail
. "$(dirname "$0")/lib.sh"
need_nonroot

# Functions used on both machines (sent to the Envy verbatim).
COMMON=$(cat <<'EOF'
fails=0
ok()   { echo "  ok    $*"; }
bad()  { echo "  FAIL  $*"; fails=$((fails + 1)); }
warn() { echo "  warn  $*"; }
snapshot() { # $1 = Wi-Fi interface whose power-save state is recorded (laptop only)
  local f="$HOME/$STAGE_DIR/before.txt" k
  if [ -e "$f" ]; then ok "kernel settings snapshot kept ($f, $(stat -c %y "$f" | cut -d. -f1))"; return; fi
  mkdir -p "$HOME/$STAGE_DIR"
  { for k in $SYSCTL_KEYS; do printf '%s=%s\n' "$k" "$(sysctl -n "$k" 2> /dev/null || echo absent)"; done
    [ -n "${1:-}" ] && printf 'wifi_power_save=%s\n' "$(iw dev "$1" get power_save 2> /dev/null | awk '{print $NF}')"
  } > "$f"
  ok "kernel settings saved to $f"
}
ports_free() { # TCP ports given as a regex alternation
  local busy
  busy=$(ss -Hltn | awk '{print $4}' | grep -E ":($1)\$" | tr '\n' ' ')
  [ -z "$busy" ] && ok "TCP ports free: $1" || bad "TCP ports in use: $busy"
}
EOF
)
eval "$COMMON"

echo "== laptop ($(hostname))"
ip -4 -br addr show dev "$AGENT_IFACE" 2> /dev/null | grep -qw "$AGENT_IP" \
  && ok "$AGENT_IP on $AGENT_IFACE" || bad "$AGENT_IP is not on $AGENT_IFACE (update mh.env)"
[ -e /usr/local/bin/k3s ] && bad "k3s is already installed here" || ok "k3s not installed"
ports_free '6444|10248|10249|10250|10256'
avail=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
[ "$avail" -ge 5 ] && ok "root file system: $avail GB free" || bad "root file system: only $avail GB free"
mem=$(awk '/MemAvailable/ { printf "%d", $2 / 1048576 }' /proc/meminfo)
[ "$mem" -ge 3 ] && ok "memory available: $mem GiB" \
  || warn "memory available: $mem GiB; close applications (the pods here may use up to 1.3 GiB)"
[ -e "$HOME/.local/bin/kubectl" ] && warn "~/.local/bin/kubectl exists and would shadow bin/kubectl in the trace scripts"
[ -x "$STAGE/bin/kubectl" ] && ok "kubectl copy: $("$STAGE/bin/kubectl" version --client 2> /dev/null | head -1)" \
  || warn "no $STAGE/bin/kubectl (step 4); bin/kubectl will use 'k3s kubectl' instead"
[ -s "$TOKEN_PATH" ] && ok "token file" || bad "no token at $TOKEN_PATH (step 2)"
for f in dl/k3s dl/sha256sum-amd64.txt dl/install.sh grace-v2.tar.zst; do
  [ -s "$STAGE/$f" ] || bad "missing $STAGE/$f"
done
( cd "$STAGE/dl" 2> /dev/null && grep -E '[[:space:]]k3s$' sha256sum-amd64.txt | sha256sum -c --quiet - > /dev/null 2>&1 ) \
  && ok "k3s binary checksum" || bad "k3s binary checksum"
[ "$(timedatectl show -p NTPSynchronized --value 2> /dev/null)" = yes ] && ok "clock synchronised (NTP)" || warn "clock not NTP-synchronised"
echo "  info  Wi-Fi: $(iw dev "$AGENT_IFACE" get power_save 2> /dev/null); $(iw dev "$AGENT_IFACE" link 2> /dev/null | grep -E 'freq|signal' | tr -s '\t\n' '  ')"

echo "== link to the Envy"
if envy true; then ok "ssh $ENVY"; else bad "ssh $ENVY (BatchMode) fails"; echo "preflight stopped"; exit 1; fi
ping -c 3 -W 2 -M do -s 1472 "$SERVER_IP" > /dev/null 2>&1 \
  && ok "1500-byte frames with DF pass (flannel's VXLAN MTU of 1450 fits)" \
  || bad "1500-byte frames do not pass; see README.md, risks (MTU)"
echo "  info  ping: $(ping -c 10 -q "$SERVER_IP" | tail -1)"
echo "  info  $(clock_offset)"

echo "== Envy"
{
  printf 'SERVER_IP=%q SERVER_IFACE=%q STAGE_DIR=%q TOKEN_FILE=%q ENVY_REPO=%q\n' \
    "$SERVER_IP" "$SERVER_IFACE" "$STAGE_DIR" "$TOKEN_FILE" "$ENVY_REPO"
  printf 'SYSCTL_KEYS=%q\n' "$SYSCTL_KEYS"
  printf '%s\n' "$COMMON"
  # one function, so that bash reads all of it before running it (stdin is the script itself)
  cat <<'EOF'
remote_main() {
ip -4 -br addr show dev "$SERVER_IFACE" 2> /dev/null | grep -qw "$SERVER_IP" \
  && ok "$SERVER_IP on $SERVER_IFACE" || bad "$SERVER_IP is not on $SERVER_IFACE (update mh.env)"
[ -e /usr/local/bin/k3s ] && bad "k3s is already installed there" || ok "k3s not installed"
ports_free '2379|2380|2381|6443|6444|10248|10249|10250|10256|10257|10259'
ss -Hlun | awk '{print $4}' | grep -q ':8472$' && bad "UDP 8472 in use" || ok "UDP 8472 free"
running=$(docker ps --format '{{.Names}}' 2> /dev/null | tr '\n' ' ')
[ -z "$running" ] && ok "no containers running" || warn "containers running: $running(step 3: stop the kind cluster)"
n=$(pgrep -c beam.smp || true)
[ "${n:-0}" -eq 0 ] && ok "no BEAM processes" || warn "$n BEAM processes (a measurement still running?)"
echo "  info  load $(cut -d' ' -f1-3 /proc/loadavg) on $(nproc) threads"
avail=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
[ "$avail" -ge 5 ] && ok "root file system: $avail GB free" || bad "root file system: only $avail GB free"
for f in dl/k3s dl/sha256sum-amd64.txt dl/install.sh grace-v2.tar.zst; do
  [ -s "$HOME/$STAGE_DIR/$f" ] || bad "missing ~/$STAGE_DIR/$f"
done
( cd "$HOME/$STAGE_DIR/dl" 2> /dev/null && grep -E '[[:space:]]k3s$' sha256sum-amd64.txt | sha256sum -c --quiet - > /dev/null 2>&1 ) \
  && ok "k3s binary checksum" || bad "k3s binary checksum"
[ -s "$HOME/$TOKEN_FILE" ] && ok "token file" || bad "missing ~/$TOKEN_FILE"
[ -s "$HOME/$ENVY_REPO/code/k8s/multihost/setup_server.sh" ] && ok "scripts copied" || bad "scripts not copied (step 1)"
systemctl is-active --quiet ufw && ok "ufw active (setup_server.sh adds the grace-mh rules)" || warn "ufw not active"
[ "$(timedatectl show -p NTPSynchronized --value 2> /dev/null)" = yes ] && ok "clock synchronised (NTP)" || warn "clock not NTP-synchronised"
snapshot
echo "ENVY_FAILS=$fails"
}
remote_main < /dev/null
EOF
} | envy 'bash -s' | tee "$STAGE/preflight_envy.txt"
envy_fails=$(grep -o 'ENVY_FAILS=[0-9]*' "$STAGE/preflight_envy.txt" | cut -d= -f2)

echo "== laptop snapshot"
snapshot "$AGENT_IFACE"

if [ "$fails" -eq 0 ] && [ "${envy_fails:-1}" -eq 0 ]; then
  echo "preflight passed"
else
  echo "preflight found problems (FAIL lines above)"; exit 1
fi
