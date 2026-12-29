#!/usr/bin/env bash
# Start every local Docker compose stack, plus the Cloudflare tunnel, once the
# Docker daemon is up. Called at boot by the docker-boot-stacks user service,
# and once by rebuild-server.sh on a fresh machine.
#
# "up -d" creates missing containers and leaves running ones alone, so this is
# safe to run any number of times.
set -u

DOCKER=/usr/bin/docker
DOWNLOADS="$HOME/Downloads"
LOG_DIR="$HOME/.local/state/docker-boot-stacks"
LOG="$LOG_DIR/boot.log"
TUNNEL_ENV="$HOME/.config/cloudflared/tunnel.env"   # contains TUNNEL_TOKEN=...

# compose project folders, relative to ~/Downloads
STACKS=(
  ols-docker-env
  homeassistant
  immich
  sportsagent
  waha
  interview
  Hi.Events/docker/all-in-one
)

mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG") 2>&1
echo "=== $(date -Is) docker-boot-stacks ==="

for _ in $(seq 1 60); do
  "$DOCKER" info >/dev/null 2>&1 && break
  sleep 2
done
if ! "$DOCKER" info >/dev/null 2>&1; then
  echo "docker daemon not ready after 120s"
  exit 1
fi

rc=0
for s in "${STACKS[@]}"; do
  dir="$DOWNLOADS/$s"
  if ! ls "$dir"/docker-compose.y*ml "$dir"/compose.y*ml >/dev/null 2>&1; then
    echo "skip $s: no compose file in $dir"
    continue
  fi
  echo "+ compose up -d: $s"
  "$DOCKER" compose --project-directory "$dir" up -d || { echo "FAILED: $s"; rc=1; }
done

# Cloudflare tunnel: reuse any existing cloudflared container, else create one.
cf=$("$DOCKER" ps -aq --filter ancestor=cloudflare/cloudflared:latest | head -1)
if [ -n "$cf" ]; then
  echo "+ start cloudflared ($cf)"
  "$DOCKER" start "$cf" >/dev/null || { echo "FAILED: cloudflared"; rc=1; }
elif [ -f "$TUNNEL_ENV" ]; then
  echo "+ create cloudflared container"
  "$DOCKER" run -d --name cloudflared --restart unless-stopped \
    --env-file "$TUNNEL_ENV" cloudflare/cloudflared:latest tunnel --no-autoupdate run \
    || { echo "FAILED: cloudflared"; rc=1; }
else
  echo "skip cloudflared: no container and no $TUNNEL_ENV"
fi

echo "=== done $(date -Is) rc=$rc ==="
exit "$rc"
