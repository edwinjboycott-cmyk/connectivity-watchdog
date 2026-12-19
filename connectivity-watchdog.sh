#!/usr/bin/env bash
# Connectivity self-heal watchdog for a Linux box running the PIA VPN alongside Tailscale.
# Runs every 60 s (connectivity-watchdog.timer, systemd --user).
# Why: with PIA connected (kill switch on), the machine can silently lose Tailscale: it can't reach its own
# tailnet peers, or tailscaled can't reach its coordination server, while normal web traffic still works.
#
# Checks (all must pass):
#   internet  real web request with a browser User-Agent (bare curl gets false 403s) to two sites
#   ts_self   tailscale BackendState=Running and Self.Online=true
#   tailnet   a peer that answers on the LAN must also answer on its Tailscale IP
# If something fails THRESHOLD times in a row AND PIA is not "Disconnected": first try re-arming PIA's split
# tunnel; if still broken `piactl disconnect`, then `tailscale up` if Tailscale is still not online, then
# one notification. A healthy connection is never touched, PIA on or off. PIA is never turned ON by this script.
# With PIA off it only tries `tailscale up` and tells you.
#
# Modes:  (none) = timer run | status = print checks, change nothing | repair = check now, fix if broken
#         force = disconnect PIA + tailscale up no matter what
# Test:   CW_SIM_INTERNET=0|1 CW_SIM_TS_SELF=0|1 CW_SIM_TAILNET=ok|fail|na CW_SIM_PIA=Connected ...
#         Any CW_SIM_* turns on dry-run (nothing is executed, separate state file, log lines say DRY-RUN).
# Settings: ./config (copy config.example), or the same variables in the environment.
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
if [ -f "$DIR/config" ]; then . "$DIR/config"; elif [ -f "$DIR/config.example" ]; then . "$DIR/config.example"; fi
CONF_DIR=$HOME/.config/connectivity-watchdog
STATE_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/connectivity-watchdog
LOG=$STATE_DIR/watchdog.log
PIACTL=${CW_PIACTL:-/opt/piavpn/bin/piactl}
NOTIFY=${CW_NOTIFY_CMD:-}      # command that reads the message on stdin; empty = log/print only
HOST=$(hostname -s)
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36'
THRESHOLD=${CW_THRESHOLD:-2}   # failing checks in a row before acting (2 x 60 s)
TS_GRACE=${CW_TS_GRACE:-5}   # same, when ONLY the Tailscale "Online" flag is down (internet ok, peers answer)
PEER_LAN_FALLBACK=${CW_PEER_LAN_FALLBACK:-}   # optional "TAILSCALE_IP=LAN_IP" of a peer, used if tailscale shows no direct path
MODE=${1:-run}

DRY=${CW_DRYRUN:-0}
[ -n "${CW_SIM_INTERNET:-}${CW_SIM_TS_SELF:-}${CW_SIM_TAILNET:-}${CW_SIM_PIA:-}" ] && DRY=1
STATE=$STATE_DIR/state; [ "$DRY" = 1 ] && STATE=$STATE_DIR/state.dryrun
mkdir -p "$STATE_DIR" "$CONF_DIR"
TAG=""; [ "$DRY" = 1 ] && TAG="DRY-RUN "
log() { echo "$(date '+%F %T') ${TAG}$*" >> "$LOG"; [ "$MODE" != run ] && echo "${TAG}$*"; return 0; }
act() { if [ "$DRY" = 1 ]; then log "would run: $*"; return 0; fi; log "running: $*"; timeout 40 "$@" >> "$LOG" 2>&1; }
notify() { # CW_TEST_NOTIFY=1 lets a dry run send ONE real, labeled message
  if [ "$DRY" = 1 ] && [ "${CW_TEST_NOTIFY:-0}" != 1 ]; then log "would notify: $1"; return 0; fi
  local m=$1 i; [ "$DRY" = 1 ] && m="TEST ONLY, nothing is wrong: $1"
  if [ -z "$NOTIFY" ]; then log "notify (no CW_NOTIFY_CMD set): $m"; return 0; fi
  for i in 1 2 3; do printf '%s\n' "$m" | sh -c "$NOTIFY" >/dev/null 2>&1 && { log "notified: $m"; return 0; }; sleep 5; done
  log "notify FAILED: $m"; return 1; }

# ---------- probes ----------
web() { local c; c=$(curl -sS -o /dev/null -m 8 -A "$UA" -w '%{http_code}' "$1" 2>/dev/null); [[ "$c" =~ ^(200|204|301|302)$ ]]; }
probe_internet() { [ -n "${CW_SIM_INTERNET:-}" ] && { echo "$CW_SIM_INTERNET"; return; }
  if web https://www.google.com || web https://www.cloudflare.com/cdn-cgi/trace; then echo 1; else echo 0; fi; }
ts_json() { timeout 10 tailscale status --json 2>/dev/null | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print("self 0"); sys.exit()
print("self", 1 if d.get("BackendState")=="Running" and d.get("Self",{}).get("Online") else 0)
for p in (d.get("Peer") or {}).values():
    if not p.get("Online") or not p.get("TailscaleIPs"): continue
    cur=(p.get("CurAddr") or "").rsplit(":",1)[0]
    print("peer", p["TailscaleIPs"][0], cur if cur.startswith(("192.168.","10.","172.")) else "-")'; }
probe_pia() { [ -n "${CW_SIM_PIA:-}" ] && { echo "$CW_SIM_PIA"; return; }
  local s; s=$(timeout 8 "$PIACTL" get connectionstate 2>/dev/null | head -1); echo "${s:-Unknown}"; }
pingok() { ping -c 2 -W 2 -q "$1" >/dev/null 2>&1; }
lan_alive() { # Windows firewalls often drop LAN pings, so fall back to ARP: REACHABLE = it answered just now
  pingok "$1" && return 0; sleep 6; ip neigh show "$1" 2>/dev/null | grep -q 'lladdr.*REACHABLE'; }
probe_tailnet() { # ok / fail / na   (fail only when a peer is alive on the LAN but does not answer on Tailscale)
  [ -n "${CW_SIM_TAILNET:-}" ] && { echo "$CW_SIM_TAILNET"; return; }
  local res=na kind ts lan
  while read -r kind ts lan; do
    [ "$kind" = peer ] || continue
    if [ "$lan" = - ]; then case "$PEER_LAN_FALLBACK" in "$ts="*) lan=${PEER_LAN_FALLBACK#*=};; *) continue;; esac; fi
    if pingok "$ts"; then echo ok; return; fi
    lan_alive "$lan" && res=fail
  done <<<"$TSJ"
  echo $res; }
check() {
  TSJ=$(ts_json)
  INTERNET=$(probe_internet)
  TS_SELF=${CW_SIM_TS_SELF:-$(sed -n 's/^self //p' <<<"$TSJ" | head -1)}; TS_SELF=${TS_SELF:-0}
  TAILNET=$(probe_tailnet)
  PIA=$(probe_pia)
  PROBLEMS=""
  [ "$INTERNET" = 1 ] || PROBLEMS="no internet"
  [ "$TS_SELF" = 1 ]  || PROBLEMS="${PROBLEMS:+$PROBLEMS, }Tailscale offline"
  [ "$TAILNET" = fail ] && PROBLEMS="${PROBLEMS:+$PROBLEMS, }Tailscale traffic blocked (a peer answers on the LAN but not on Tailscale)"
  SUMMARY="internet=$INTERNET ts_self=$TS_SELF tailnet=$TAILNET pia=$PIA"
}
pia_is_on() { case "$PIA" in Disconnected|Unknown) return 1;; *) return 0;; esac; }

ts_bypassed() { grep -q piavpnexclusions "/proc/$(pgrep -xo tailscaled)/cgroup" 2>/dev/null; }
split_on() { grep -q '"splitTunnelEnabled":true' /opt/piavpn/etc/settings.json 2>/dev/null; }
recover() { # $1 = why. First try re-arming PIA's split tunnel; else disconnect PIA (only if on), bring Tailscale back, re-check.
  local i; DID=""
  # PIA sometimes refuses to put tailscaled in its bypass group ("wrong mount namespace" in its daemon log).
  # Toggling split tunnel off/on makes it pick tailscaled up. Try that before turning PIA off.
  if [ "${2:-}" != force ] && pia_is_on && split_on && ! ts_bypassed; then
    act "$PIACTL" -u applysettings '{"splitTunnelEnabled":false}'; [ "$DRY" = 1 ] || sleep 3
    act "$PIACTL" -u applysettings '{"splitTunnelEnabled":true}'; DID="re-armed PIA split tunnel for Tailscale"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do [ "$DRY" = 1 ] && break; sleep 5; check; [ -z "$PROBLEMS" ] && return 0; done
  fi
  if pia_is_on || [ "${2:-}" = force ]; then act "$PIACTL" disconnect; DID="${DID:+$DID, then }disconnected PIA"; fi
  for i in 1 2 3 4 5 6; do [ "$DRY" = 1 ] && break; sleep 5; check; [ -z "$PROBLEMS" ] && break; done
  if [ "$DRY" != 1 ] && [ "$TS_SELF" != 1 ]; then
    systemctl is-active --quiet tailscaled || log "tailscaled service is not running (starting it needs sudo: sudo systemctl start tailscaled)"
    act tailscale up; DID="${DID:+$DID, }ran tailscale up"; sleep 10; check
  elif [ "$DRY" = 1 ]; then act tailscale up; fi
}

# ---------- one-shot modes ----------
case "$MODE" in
  status) check; echo "$SUMMARY -> ${PROBLEMS:-ok}"; exit 0;;
  repair|force)
    check; log "$MODE requested: $SUMMARY -> ${PROBLEMS:-ok}"
    if [ "$MODE" = repair ] && [ -z "$PROBLEMS" ]; then echo "RESULT ok nothing-to-fix $SUMMARY"; exit 0; fi
    why=${PROBLEMS:-forced}; recover "$why" "$([ "$MODE" = force ] && echo force)"
    log "after $MODE: ${DID:-no action possible} -> $SUMMARY -> ${PROBLEMS:-ok}"
    notify "$HOST repair ($MODE): $why. ${DID:-Nothing I could do}. Now: ${PROBLEMS:-OK}."
    echo "RESULT $([ -z "$PROBLEMS" ] && echo ok || echo broken) ${DID// /-} $SUMMARY"; exit 0;;
  run) ;;
  *) echo "usage: $0 [status|repair|force]"; exit 2;;
esac

# ---------- timer run ----------
fails=0; acted=0; alerted=0; since=0; pending=""; last_ok_log=0
if [ -f "$STATE" ]; then while IFS='=' read -r k v; do
  case "$k" in fails|acted|alerted|since|last_ok_log) [[ "$v" =~ ^[0-9]+$ ]] && printf -v "$k" '%s' "$v";; pending) pending=$v;; esac
done < "$STATE"; fi
now=$(date +%s)
check

if [ -z "$PROBLEMS" ]; then
  if [ -n "$pending" ]; then notify "$pending" && pending=""; fi
  if [ "$alerted" = 1 ] && [ "$acted" = 0 ]; then notify "$HOST connectivity is OK again (was bad for about $(( (now - since + 30) / 60 )) min)."; fi
  if [ "$fails" -gt 0 ] || [ $(( now - last_ok_log )) -ge 1800 ]; then log "ok ($SUMMARY)"; last_ok_log=$now; fi
  fails=0; acted=0; alerted=0; since=0
else
  fails=$((fails + 1)); [ "$since" = 0 ] && since=$now
  log "PROBLEM #$fails: $PROBLEMS ($SUMMARY)"
  # Internet fine and Tailscale peers still answer, only Tailscale's own "Online" flag is down. That
  # happens for a few minutes after PIA reconnects (control long-poll stalls), so don't kill PIA for it: nudge
  # Tailscale (debug rebind) at the 2nd failure and only act after TS_GRACE failures (about 5 min).
  need=$THRESHOLD
  if [ "$PROBLEMS" = "Tailscale offline" ] && [ "$INTERNET" = 1 ] && [ "$TAILNET" != fail ]; then
    need=$TS_GRACE
    [ "$fails" = "$THRESHOLD" ] && [ "$DRY" != 1 ] && { timeout 15 tailscale debug rebind >/dev/null 2>&1; log "Tailscale only: nudged it (tailscale debug rebind), waiting up to $TS_GRACE checks before touching PIA"; }
    # CW_TS_NEVER_KILL_PIA=1 (default): for a Tailscale-only problem NEVER switch PIA off, just tell you once.
    # Set it to 0 to let the watchdog disconnect PIA for this case too (after CW_TS_GRACE checks).
    if [ "${CW_TS_NEVER_KILL_PIA:-1}" = 1 ]; then
      need=999999
      [ "$fails" = "$TS_GRACE" ] && [ "$alerted" = 0 ] && { notify "$HOST: Tailscale has been offline for about $TS_GRACE min while PIA is on (internet is fine). I left PIA ON. Remote access over Tailscale may not work until PIA is switched off or the fix in fixes/ is installed."; alerted=1; log "Tailscale only: alerted, PIA left on"; }
    fi
  fi
  if [ "$fails" -ge "$need" ] && [ "$acted" = 0 ]; then
    why=$PROBLEMS
    if [ -e "$CONF_DIR/alert-only" ]; then
      [ "$alerted" = 0 ] && { notify "$HOST connectivity problem: $why. PIA is $PIA. Auto-fix is switched off (alert-only), so nothing was changed."; alerted=1; }
    elif pia_is_on; then
      recover "$why"; acted=1; alerted=1
      if [ -z "$PROBLEMS" ] && [ "$DID" = "re-armed PIA split tunnel for Tailscale" ]; then msg="$HOST: PIA had stopped letting Tailscale skip the VPN ($why). I re-armed PIA's split tunnel and it works again. PIA stays ON."
      elif [ -z "$PROBLEMS" ] || [ "$DRY" = 1 ]; then msg="$HOST lost connectivity ($why) while PIA was on. I auto-disconnected PIA to recover (${DID}). It is working again. PIA stays off until you turn it on."
      else msg="$HOST lost connectivity ($why). I auto-disconnected PIA (${DID}) but it is STILL broken: $PROBLEMS."; fi
      log "auto-recover done: $DID -> $SUMMARY -> ${PROBLEMS:-ok}"
      notify "$msg" || pending=$msg       # no internet yet: send it on the first good check
      [ -z "$PROBLEMS" ] && [ "$DRY" != 1 ] && { fails=0; since=0; }
    else
      # PIA is off: not a VPN problem. Only the harmless step, then tell the user once.
      [ "$TS_SELF" = 1 ] || act tailscale up
      acted=1; alerted=1
      msg="$HOST connectivity problem: $why. PIA is off, so this is something else (router, cable, Tailscale). I tried 'tailscale up' only."
      notify "$msg" || pending="Earlier, since $(date -d "@$since" '+%-I:%M %p'): $msg"
      acted=0   # keep 'OK again' message for this case
    fi
  fi
fi
printf 'fails=%s\nacted=%s\nalerted=%s\nsince=%s\nlast_ok_log=%s\npending=%s\n' "$fails" "$acted" "$alerted" "$since" "$last_ok_log" "$pending" > "$STATE"
[ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1000000 ] && mv -f "$LOG" "$LOG.1"
exit 0
