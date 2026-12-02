#!/usr/bin/env bash
# Makes the Cloudflare Tunnel refuse any key agreement that isn't
# post-quantum, or lets it choose again. Run from anywhere:
#
#   ./scripts/tunnel-post-quantum.sh            # how things stand
#   ./scripts/tunnel-post-quantum.sh on         # require it
#   ./scripts/tunnel-post-quantum.sh off        # prefer it (cloudflared's own default)
#
# Left alone, cloudflared offers the hybrid key agreement (X25519MLKEM768)
# first and a classical one after it, and Cloudflare picks the first. "on"
# takes the classical one off the list (TUNNEL_POST_QUANTUM=true in .env), so
# a connection that can't be post-quantum isn't made at all.
#
# That is the risk in it: a tunnel that can't connect is a DrivePost nobody
# can reach from outside. So "on" restarts the tunnel, waits for it to say it
# is connected, and if it doesn't say so in time puts .env back as it was and
# restarts it again. (A cloudflared from before May 2026 could only do this
# over QUIC, and a network that blocks QUIC would have left it with nothing.)
set -euo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
cd "$REPO"
NAME=TUNNEL_POST_QUANTUM
WAIT="${TUNNEL_WAIT_SECONDS:-90}"
COMPOSE=(docker compose --profile tunnel)

if ! grep -Eq '^TUNNEL_TOKEN=.+' .env 2>/dev/null; then
  echo "This machine has no tunnel set up (no TUNNEL_TOKEN in $REPO/.env), so there is nothing to change." >&2
  exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
  echo "This user can't run 'docker compose'." >&2
  exit 1
fi

setting() { grep -E "^$NAME=" .env | tail -1 | cut -d= -f2- | tr -d '"'"'"' \r' || true; }
required() { case "$(setting | tr 'A-Z' 'a-z')" in true | 1 | t) return 0 ;; *) return 1 ;; esac; }

# Write the setting into .env, or take it out (no argument). The file is
# written in place, so it stays the same file with the same permissions.
write_setting() {
  local kept
  kept="$(grep -Ev "^$NAME=" .env || true)"
  {
    printf '%s\n' "$kept"
    if [ -n "${1:-}" ]; then printf '%s=%s\n' "$NAME" "$1"; fi
  } > .env
}

# What the tunnel has said since `$1` (a time), newest last.
said_since() { "${COMPOSE[@]}" logs --no-color --no-log-prefix --since "$1" cloudflared 2>/dev/null || true; }

# Start the tunnel with what .env now says, and wait for it to be connected.
restart_and_wait() {
  local since waited=0
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # (Only the tunnel: the app, and whatever is playing, is left alone.)
  "${COMPOSE[@]}" up -d --no-deps --force-recreate cloudflared >/dev/null 2>&1 || return 1
  while [ "$waited" -lt "$WAIT" ]; do
    if said_since "$since" | grep -q 'Registered tunnel connection'; then return 0; fi
    sleep 3
    waited=$((waited + 3))
  done
  return 1
}

status() {
  local all offers protocol version
  if required; then echo "Post-quantum is required: the tunnel makes no connection without it."
  else echo "Post-quantum is preferred, not required (cloudflared's own default)."; fi
  all="$("${COMPOSE[@]}" logs --no-color --no-log-prefix cloudflared 2>/dev/null || true)"
  if [ -z "$all" ]; then
    echo "The tunnel isn't running: docker compose --profile tunnel up -d"
    return
  fi
  version="$(printf '%s\n' "$all" | grep -oE 'Version [0-9][0-9.]+' | tail -1 || true)"
  offers="$(printf '%s\n' "$all" | grep -oE 'curve preferences: \[[^]]*\]' | tail -1 || true)"
  protocol="$(printf '%s\n' "$all" | grep 'Registered tunnel connection' | grep -oE 'protocol=[a-z0-9]+' | tail -1 || true)"
  [ -n "$version" ] && echo "cloudflared: ${version#Version }"
  if [ -n "$protocol" ]; then echo "Connected over: ${protocol#protocol=}"
  else echo "The tunnel hasn't said it is connected. Its last lines:"; printf '%s\n' "$all" | tail -5; fi
  if [ -n "$offers" ]; then
    echo "It offers, in this order: ${offers#curve preferences: }"
    case "$offers" in
      *CurveP256*) echo "  (X25519MLKEM768 is the post-quantum one and Cloudflare takes the first it can. CurveP256, the last, is classical.)" ;;
      *) echo "  (Post-quantum only.)" ;;
    esac
  fi
  return 0
}

case "${1:-status}" in
  status)
    status
    ;;
  on)
    if required; then echo "Already required."; status; exit 0; fi
    before="$(setting)"
    write_setting true
    echo "Restarting the tunnel with post-quantum required, and waiting up to ${WAIT}s for it to connect..."
    if restart_and_wait; then
      echo "Connected. The tunnel now refuses anything but a post-quantum key agreement."
      status
    else
      write_setting "$before"
      echo "It didn't connect that way, so .env is back as it was and the tunnel is restarting as before." >&2
      if restart_and_wait; then echo "The tunnel is connected again, with post-quantum preferred." >&2
      else echo "The tunnel hasn't connected again yet. Look at: docker compose --profile tunnel logs cloudflared" >&2; fi
      echo "An older cloudflared can only require it over QUIC. To get the current one: docker compose --profile tunnel pull cloudflared" >&2
      exit 1
    fi
    ;;
  off)
    if ! required && [ -z "$(setting)" ]; then echo "Already preferred, not required."; exit 0; fi
    write_setting ""
    echo "Restarting the tunnel with post-quantum preferred..."
    if restart_and_wait; then echo "Connected."; status
    else echo "The tunnel hasn't connected yet. Look at: docker compose --profile tunnel logs cloudflared" >&2; exit 1; fi
    ;;
  *)
    echo "Usage: $0 [status|on|off]" >&2
    exit 2
    ;;
esac
