#!/usr/bin/env bash
# Control for the connectivity watchdog:  ./cw on|off|status|alert-only|auto|log [n]|test
D=$(cd "$(dirname "$0")" && pwd); C=$HOME/.config/connectivity-watchdog; U=$HOME/.config/systemd/user
S=${XDG_STATE_HOME:-$HOME/.local/state}/connectivity-watchdog
case "${1:-status}" in
  on)  mkdir -p "$U" "$C"; sed "s|%h/connectivity-watchdog|$D|g" "$D"/systemd/connectivity-watchdog.service > "$U"/connectivity-watchdog.service
       cp "$D"/systemd/connectivity-watchdog.timer "$U"/; systemctl --user daemon-reload
       systemctl --user enable --now connectivity-watchdog.timer && echo "Watchdog ON (checks every 60 s).";;
  off) systemctl --user disable --now connectivity-watchdog.timer && echo "Watchdog OFF.";;
  alert-only) mkdir -p "$C"; touch "$C/alert-only"; echo "Alert-only: it will notify you but never touch PIA.";;
  auto) rm -f "$C/alert-only"; echo "Auto-fix on: it disconnects PIA when PIA breaks connectivity.";;
  log) tail -n "${2:-30}" "$S/watchdog.log";;
  test) # safe drill: pretends the internet is gone with PIA on; runs nothing real
       rm -f "$S/state.dryrun"
       for i in 1 2; do CW_SIM_INTERNET=0 CW_SIM_PIA=Connected "$D/connectivity-watchdog.sh"; done
       grep DRY-RUN "$S/watchdog.log" | tail -6;;
  status) echo "timer: $(systemctl --user is-active connectivity-watchdog.timer 2>/dev/null), mode: $([ -e "$C/alert-only" ] && echo alert-only || echo auto-fix)"
       "$D/connectivity-watchdog.sh" status; tail -n 3 "$S/watchdog.log" 2>/dev/null;;
  *) echo "usage: cw on|off|status|alert-only|auto|log [n]|test";;
esac
