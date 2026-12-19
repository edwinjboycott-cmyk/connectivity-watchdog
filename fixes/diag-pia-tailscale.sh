#!/bin/sh
# Read-only diagnosis while PIA is connected and Tailscale is broken (changes nothing):
#   sudo sh fixes/diag-pia-tailscale.sh
# Saves ip rules, routing tables, firewall packet counters (which rule is rejecting Tailscale), the nftables
# ruleset and tailscaled's sockets to ./pia-diag-<time>.txt in the current folder. Review it before sharing:
# it contains your IP addresses.
[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
OUT=$PWD/pia-diag-$(date +%F-%H%M).txt
{ date; echo "== PIA: $(piactl get connectionstate 2>&1)"
  echo "== ip rule"; ip rule; echo "== ip -6 rule"; ip -6 rule; echo "== route main"; ip route show table main
  for t in piavpnrt piavpnWgrt piavpnOnlyrt piavpnFwdrt 52; do echo "== route $t"; ip route show table $t 2>&1; done
  echo "== filter OUTPUT counters"; iptables -L OUTPUT -v -n --line-numbers
  echo "== piavpn.OUTPUT"; iptables -L piavpn.OUTPUT -v -n
  for c in piavpn.r.100.blockAll piavpn.r.230.allowBypassApps; do echo "== $c"; iptables -L $c -v -n; done
  echo "== mangle"; iptables -t mangle -L -v -n; echo "== nft"; nft list ruleset 2>&1 | head -400
  echo "== tailscaled cgroup"; cat /proc/"$(pgrep -xo tailscaled)"/cgroup
  echo "== tailscaled sockets"; ss -tnpe 2>/dev/null | grep tailscaled | head -20; } > "$OUT" 2>&1
[ -n "${SUDO_UID:-}" ] && chown "$SUDO_UID:$SUDO_GID" "$OUT"
echo "saved $OUT"
