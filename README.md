# 🛟 connectivity-watchdog

**Your VPN just cut you off from your own machine. This puts it back in about two minutes, by itself.**

A small bash watchdog for Linux boxes that run the **PIA VPN** (Private Internet Access) and **Tailscale** at the
same time. With PIA's kill switch on, the machine can quietly lose its tailnet: it can't reach its own peers, or
`tailscaled` can't reach the coordination server, while ordinary web traffic still works. If you rely on
Tailscale to reach that box remotely, you're locked out until you get to the keyboard.

Every 60 seconds this checks internet, Tailscale and the tailnet. If PIA is the thing that broke them, it
self-heals (re-arm PIA's split tunnel, then disconnect PIA, then `tailscale up`) and tells you once.

```
$ ./cw status
timer: active, mode: auto-fix
internet=1 ts_self=1 tailnet=ok pia=Connected -> ok
```

## Quick start
```bash
git clone https://github.com/edwinjboycott-cmyk/connectivity-watchdog ~/connectivity-watchdog
cd ~/connectivity-watchdog
cp config.example config          # set CW_NOTIFY_CMD (notify-send, ntfy, your own bot script...)
./cw test                         # safe drill: pretends the internet is gone with PIA on, runs nothing real
./cw on                           # installs + starts the systemd --user timer (every 60 s)
./cw status
```
User timers only run while you're logged in unless you enable lingering: `sudo loginctl enable-linger $USER`.

## How it works
Three checks, all must pass:
- **internet**: a browser-style web request to two sites (either is enough)
- **ts_self**: `tailscale status` says Running and Online
- **tailnet**: a peer that is alive on the LAN must also answer on its Tailscale IP. A peer that is simply off
  doesn't count as a failure.

If a check fails **2 runs in a row** and PIA is connected:
1. If PIA's split tunnel is on but `tailscaled` fell out of its bypass cgroup (a known PIA quirk), toggle split
   tunnel off/on and re-check for up to 60 s. Often that's enough and **PIA stays on**.
2. Otherwise `piactl disconnect`, wait, `tailscale up` if still offline, re-check.
3. One notification saying what it did and whether it worked. If there's no internet to send it, it goes out on
   the first good check.

Guard rails:
- It **never turns PIA on**, and never touches anything while everything works.
- PIA off and still broken = not a VPN problem: it only tries `tailscale up` and tells you.
- "Only Tailscale's Online flag is down, internet and peers fine" (common for a few minutes after PIA reconnects):
  it nudges Tailscale with `tailscale debug rebind` and, by default, only notifies; it won't kill your VPN for it.
- `./cw alert-only` = notify but never touch PIA; `./cw auto` = back to auto-fix.

## Commands
| | |
|---|---|
| `./cw status` | current checks + last log lines |
| `./cw on` / `./cw off` | start / stop the timer |
| `./cw alert-only` / `./cw auto` | notify only / auto-fix |
| `./cw test` | dry-run drill (nothing real is executed) |
| `./cw log 50` | log (`~/.local/state/connectivity-watchdog/watchdog.log`) |
| `./connectivity-watchdog.sh repair` | check now, fix only if broken |
| `./connectivity-watchdog.sh force` | disconnect PIA + `tailscale up` regardless |

Simulate anything without touching the network: `CW_SIM_INTERNET=0|1 CW_SIM_TS_SELF=0|1
CW_SIM_TAILNET=ok|fail|na CW_SIM_PIA=Connected ./connectivity-watchdog.sh` (any `CW_SIM_*` = dry run).

## Making PIA and Tailscale actually get along (optional, root)
The watchdog is the safety net. `fixes/install-pia-tailscale-fix.sh` is the actual fix that let Tailscale stay
online with PIA connected and the kill switch on; the comments explain each part:
- ip rule priority 60: Tailscale addresses use Tailscale's routing table before PIA's rules grab them
- ip rule priority 61: `tailscaled`'s own marked packets use the main table
- a firewall ACCEPT for PIA's own bypass-app mark, kept first by a 1-minute root timer, because PIA's kill switch
  can reject the very split-tunnel apps it marked
Plus PIA split tunnel with `/usr/sbin/tailscaled` and the Tailscale subnets set to bypass.
`fixes/diag-pia-tailscale.sh` is a read-only dump of rules and counters for when it still breaks.
Undo: `sudo sh fixes/install-pia-tailscale-fix.sh --uninstall`.

## Config
`./config` (copy of `config.example`, shell syntax; env vars work too): `CW_NOTIFY_CMD` (reads the message on
stdin; empty = log only), `CW_THRESHOLD`, `CW_TS_GRACE`, `CW_TS_NEVER_KILL_PIA`, `CW_PEER_LAN_FALLBACK`,
`CW_PIACTL`.

## Ideas welcome
Other VPN clients (Mullvad, ProtonVPN, NordVPN CLI), a WireGuard-only mode, or a way to fix PIA's Advanced Kill
Switch for good? **Open an issue.** PRs welcome.

MIT licensed.
