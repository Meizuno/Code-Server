#!/bin/sh
# Entrypoint (runs as coder, uid 1000): start the ROOTLESS inner Docker
# daemon, wait until it is ready, then hand off to code-server's stock
# entrypoint.
set -eu

export XDG_RUNTIME_DIR=/run/user/1000
export DOCKER_HOST=unix:///run/user/1000/docker.sock

# /run is a root-owned tmpfs, so the per-user runtime dir cannot be baked
# into the image; create it at startup (0700, owned by coder, per the XDG
# spec). coder has passwordless sudo in the codercom/code-server base image.
#
# /run is NOT a tmpfs in a plain container, so the runtime dir survives a
# container restart (restart policy, `docker compose restart`). Stale pid
# files left there (docker.pid, docker/containerd/containerd.pid) then point
# at PIDs that the new container reuses for unrelated processes; dockerd
# believes containerd is still running, waits for a socket that never
# appears, and dies with "timeout waiting for containerd to start". Nothing
# is running yet at this point, so wipe it. (Images/volumes live in
# ~/.local/share/docker on the persistent volume, not here.)
sudo rm -rf "$XDG_RUNTIME_DIR"
sudo install -d -m 0700 -o coder -g coder "$XDG_RUNTIME_DIR"

# Launch the rootless daemon (rootlesskit + dockerd as coder, slirp4netns
# networking, fuse-overlayfs storage). Runs entirely as uid 1000 — a
# breakout from it lands as an unprivileged user, not root.
dockerd-rootless.sh >/tmp/dockerd.log 2>&1 &

# Readiness wait: rootlesskit and dockerd take a moment to create the socket
# and answer API calls. `docker info` only succeeds once the daemon is fully
# up, so poll it (1s interval, 30s cap) instead of sleeping a fixed amount.
# Without this, code-server would start fine but early `docker ...` commands
# and devcontainer builds would fail confusingly.
tries=0
until docker info >/dev/null 2>&1; do
  tries=$((tries + 1))
  if [ "$tries" -ge 30 ]; then
    echo "ERROR: rootless dockerd did not become ready within 30s." >&2
    echo "----- last lines of /tmp/dockerd.log -----" >&2
    tail -n 50 /tmp/dockerd.log >&2 || true
    exit 1
  fi
  sleep 1
done
echo "Inner rootless Docker daemon is ready."

# Guard the disk ceiling. /home/coder is meant to be a fixed-size ext4 image
# loop-mounted on the host (see setup-coder-home.sh). The failure mode is
# silent: if that mount is missing, docker's bind volume falls back to the bare
# directory on the HOST ROOT filesystem, the cap quietly disappears, and the
# sandbox can fill the disk production shares. Same size as the host disk means
# exactly that, so say so loudly rather than discovering it at 95% full.
#
# CODER_HOME_DISK_CHECK=off skips it, and only compose.arm64.yaml sets it: on a
# laptop the volume lives inside the Docker runtime's VM disk, which is large
# and has no cap to lose, so the warning would be a false alarm on every start.
# The VPS compose file never sets it, and anything but the exact value "off"
# keeps the check, so a typo cannot quietly switch it off there.
if [ "${CODER_HOME_DISK_CHECK:-on}" = "off" ]; then
  echo "Disk cap check skipped (CODER_HOME_DISK_CHECK=off — laptop setup, no cap expected)."
else
  home_fs_gb=$(df -BG --output=size /home/coder 2>/dev/null | tail -1 | tr -dc '0-9' || echo 0)
  if [ "${home_fs_gb:-0}" -gt 60 ]; then
    echo "WARNING: /home/coder sits on a ${home_fs_gb}G filesystem — the disk cap is NOT in effect." >&2
    echo "WARNING: /srv/coder-home is probably not mounted on the host; see setup-coder-home.sh." >&2
  fi
fi

# Refresh the environment CLAUDE.md so the Claude Code extension always sees the
# current description of this box. Copied on every start so image updates
# propagate past the persistent coder-home volume; the source of truth is the
# Code-Server repo, not this installed copy.
cp -f /opt/meizuno/CLAUDE.md "${HOME:-/home/coder}/CLAUDE.md" 2>/dev/null || true

# Hand off to code-server's normal entrypoint (fixuid + code-server), bound
# to all interfaces of the container; publishing to the host is restricted
# to 127.0.0.1 in the compose files. Built-in auth is disabled — access
# control is Cloudflare Access in front of the tunnel (and loopback-only
# publishing locally). Any args (CMD or CLI) are passed through.
exec /usr/bin/entrypoint.sh --bind-addr 0.0.0.0:8080 --auth none "$@"
