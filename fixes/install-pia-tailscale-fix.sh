#!/bin/sh
# Optional root fix so Tailscale keeps working while the PIA VPN (WireGuard, kill switch) is connected.
# Run once:  sudo sh fixes/install-pia-tailscale-fix.sh        Undo:  sudo sh fixes/install-pia-tailscale-fix.sh --uninstall
#
# What goes wrong with PIA connected (found by dumping ip rules + iptables while it was broken):
#  1. Routing: PIA adds "not fwmark ... lookup piavpnWgrt" at priority ~102, which sends traffic for Tailscale
#     addresses (100.64.0.0/10, fd7a:115c:a1e0::/48) into the PIA tunnel instead of tailscale0 (Tailscale's own
#     rule sits at 5270). Fix: rule priority 60 "to 100.64.0.0/10 lookup 52" (Tailscale's table).
#  2. tailscaled's own packets (fwmark 0x80000) can also get pulled into the VPN by those rules.
#     Fix: rule priority 61 "fwmark 0x80000/0xff0000 lookup main".
#  3. Kill switch: PIA marks split-tunnel "bypass" apps with 0x3211, but its own cgroup ACCEPT rule may never
#     match, so the kill switch REJECTs tailscaled ("connection refused" to the coordination server).
#     Fix: keep one OUTPUT rule "mark 0x3211 -> ACCEPT" first (IPv4 + IPv6). Only PIA sets that mark, and only on
#     apps in its bypass list, so this does exactly what PIA's own rule was meant to do. A 1-minute root timer
#     keeps it first, because PIA re-orders OUTPUT when it reconnects.
# Also set in PIA (no GUI needed):
#   piactl -u applysettings '{"splitTunnelEnabled":true}'  and add /usr/sbin/tailscaled as a "Bypass VPN" app plus
#   the subnets 100.64.0.0/10 and fd7a:115c:a1e0::/48 (Settings > Split Tunnel). Keep "Allow LAN traffic" on.
set -e
[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }

if [ "${1:-}" = --uninstall ]; then
  systemctl disable --now tailscale-pia-accept.timer tailscale-before-pia.service 2>/dev/null || true
  for T in iptables ip6tables; do
    while $T -D OUTPUT -m mark --mark 0x3211 -m comment --comment pia-bypass-fix -j ACCEPT 2>/dev/null; do :; done
  done
  rm -f /etc/systemd/system/tailscale-pia-accept.service /etc/systemd/system/tailscale-pia-accept.timer \
        /etc/systemd/system/tailscale-before-pia.service /usr/local/sbin/tailscale-pia-accept
  systemctl daemon-reload
  echo "removed"; exit 0
fi

cat > /etc/systemd/system/tailscale-before-pia.service <<'EOF'
[Unit]
Description=Route Tailscale addresses and Tailscale's own packets around PIA's VPN rules
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'ip rule show | grep -q "to 100.64.0.0/10 lookup 52" || ip rule add to 100.64.0.0/10 lookup 52 priority 60; ip -6 rule show | grep -q "to fd7a:115c:a1e0::/48 lookup 52" || ip -6 rule add to fd7a:115c:a1e0::/48 lookup 52 priority 60; ip rule show | grep -q "^61:" || ip rule add fwmark 0x80000/0xff0000 lookup main priority 61; ip -6 rule show | grep -q "^61:" || ip -6 rule add fwmark 0x80000/0xff0000 lookup main priority 61'
ExecStop=/bin/sh -c 'ip rule del to 100.64.0.0/10 lookup 52 priority 60 || true; ip -6 rule del to fd7a:115c:a1e0::/48 lookup 52 priority 60 || true; ip rule del priority 61 || true; ip -6 rule del priority 61 || true'

[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/sbin/tailscale-pia-accept <<'EOF'
#!/bin/sh
# Keep ONE ACCEPT rule at the top of OUTPUT (IPv4 + IPv6), ahead of PIA's kill switch, for PIA's own
# bypass-app mark 0x3211 (PIA's cgroup ACCEPT doesn't always match it).
for T in iptables ip6tables; do
  case "$($T -S OUTPUT 2>/dev/null | sed -n 2p)" in *pia-bypass-fix*) continue;; esac
  while $T -D OUTPUT -m mark --mark 0x3211 -m comment --comment pia-bypass-fix -j ACCEPT 2>/dev/null; do :; done
  $T -I OUTPUT 1 -m mark --mark 0x3211 -m comment --comment pia-bypass-fix -j ACCEPT
done
EOF
chmod 755 /usr/local/sbin/tailscale-pia-accept

cat > /etc/systemd/system/tailscale-pia-accept.service <<'EOF'
[Unit]
Description=Let PIA split-tunnel bypass apps (tailscaled) past PIA's kill switch
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tailscale-pia-accept
EOF
cat > /etc/systemd/system/tailscale-pia-accept.timer <<'EOF'
[Unit]
Description=Re-check every minute that the bypass ACCEPT rule is ahead of PIA's kill switch
[Timer]
OnBootSec=30
OnUnitActiveSec=60
AccuracySec=5
[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now tailscale-before-pia.service tailscale-pia-accept.timer
/usr/local/sbin/tailscale-pia-accept
ip rule show | grep -E "^6[01]:"
iptables -S OUTPUT | head -3
tailscale debug rebind 2>/dev/null || true
echo "done. Connect PIA and run ./cw status to see whether Tailscale stays online."
