#!/usr/bin/env bash
# Optional, for the control-plane delay runs (trace_cond_delay100, _delay300, _combined). Installs
# grace-netem.sh as root-owned /usr/local/sbin/grace-netem on the Envy and, unless --no-sudoers, a sudoers
# rule that lets you run that one program without a password, so that the unattended runner can switch
# the delay over ssh (sudo -n). With --no-sudoers, run the runner with NETEM_MODE=manual and type the
# commands it prints. teardown.sh removes both files.
#   sudo bash install_netem_helper.sh [--no-sudoers]
#   sudo bash install_netem_helper.sh --remove
set -euo pipefail
. "$(dirname "$0")/lib.sh"
need_root
RULE=/etc/sudoers.d/grace-netem
case "${1:-}" in
  --remove)
    [ -x "$NETEM_HELPER" ] && "$NETEM_HELPER" off
    rm -f "$NETEM_HELPER" "$RULE"
    echo "removed $NETEM_HELPER and $RULE"; exit 0 ;;
  ""|--no-sudoers) ;;
  *) die "usage: sudo bash $0 [--no-sudoers | --remove]" ;;
esac
[[ "$SERVER_IFACE" =~ ^[A-Za-z0-9._-]+$ ]] || die "odd interface name in mh.env: $SERVER_IFACE"
[[ "$AGENT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "odd agent address in mh.env: $AGENT_IP"
tmp=$(mktemp)
sed -e "s/@IFACE@/$SERVER_IFACE/" -e "s/@PEER@/$AGENT_IP/" "$MH/grace-netem.sh" > "$tmp"
install -m 0755 -o root -g root "$tmp" "$NETEM_HELPER"
if [ "${1:-}" != --no-sudoers ]; then
  printf '%s ALL=(root) NOPASSWD: %s\n' "$USER_NAME" "$NETEM_HELPER" > "$tmp"
  visudo -cf "$tmp" > /dev/null || { rm -f "$tmp"; die "sudoers rule failed visudo's check; nothing installed in sudoers.d"; }
  install -m 0440 -o root -g root "$tmp" "$RULE"
  echo "sudoers: $(cat "$RULE")"
fi
rm -f "$tmp"
"$NETEM_HELPER" show
echo "installed $NETEM_HELPER (interface $SERVER_IFACE, peer $AGENT_IP)"
