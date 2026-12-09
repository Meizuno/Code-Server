# Code-Server — VS Code in the browser + rootless Docker-in-Docker

<p align="center">
  <img src="preview/demo.gif" alt="Code-Server demo — editing in the browser, then the in-container Docker daemon and running the service" width="760"><br>
  <sub>▶ <a href="preview/demo.mp4">full-resolution MP4</a></sub>
</p>

VS Code in the browser ([code-server](https://github.com/coder/code-server)) with an inner **rootless** Docker daemon, so you can build images and run devcontainers inside it without touching the host Docker or the production stack on the same VPS.

One multi-arch image (`linux/amd64` + `linux/arm64`), built by GitHub Actions and pushed to GHCR (`ghcr.io/meizuno/code-server`). Two compose files, one per processor, independent of each other: `compose.amd64.yaml` for the VPS (x86_64) and `compose.arm64.yaml` for an Apple Silicon laptop ([below](#running-on-apple-silicon--arm64-laptop)) — no host runtime to install either way.

## How it works

- The image contains Docker Engine + rootless extras (`rootlesskit`, `slirp4netns`, `fuse-overlayfs`), Node.js 22 LTS, `@devcontainers/cli`, git and curl — **nothing more**. Language toolchains (Python, Rust, Elixir, ...) belong in per-project devcontainers.
- The inner `dockerd` runs **rootless**, as the unprivileged `coder` user (uid 1000) via user namespaces (`/etc/subuid`, `/etc/subgid`), with slirp4netns networking and fuse-overlayfs storage. Its socket is `unix:///run/user/1000/docker.sock`; its data root is `~/.local/share/docker`, which lives on the `coder-home` volume — inner images survive container re-creates.
- The entrypoint starts `dockerd-rootless.sh` in the background, polls `docker info` until the daemon is ready, then execs code-server's stock entrypoint on `0.0.0.0:8080` (published to the host on loopback only).
- Auth: code-server runs with `--auth none` — built-in password auth is disabled. Locally the port is loopback-only; on the VPS the **only** gate is Cloudflare Access in front of the tunnel, so configure Access **before** adding the ingress rule. The Cloudflare tunnel token and `cloudflared` itself stay on the host, never inside this container.

## Security posture — read this before deploying

**What this setup does NOT protect against:** running `dockerd` inside a container without a host runtime like Sysbox requires the **outer container to be `privileged: true`**. A privileged container is not a security boundary against the host — root inside it (or a kernel-level escape) can reach host devices and effectively the host itself. Making the *inner* daemon rootless does not change that.

**What it DOES give you (defense-in-depth):**

- Everything you run day-to-day — code-server, builds, devcontainers — executes as **unprivileged uid 1000**, never as root. An escape from the *inner* daemon or a devcontainer lands as a nobody-grade user inside the outer container, not root.
- The inner daemon has its own image store, network and containers — nothing inside it can see or manage the host Docker or the production stack through normal means (no host socket is mounted, `docker ps` inside shows only inner containers).
- That isolation covers the INNER daemon, not the outer container's network. The outer container joins `meizuno_tunnel` so cloudflared can reach it, and anything else on a network it joins is reachable from a shell in here, Cloudflare Access notwithstanding — Access guards the edge, not container-to-container traffic. That is exactly why this project is on a dedicated tunnel network and **not** on `meizuno_edge`: on edge, `curl http://grafana:3000/api/datasources` from this container answers in full, because Grafana deliberately runs with anonymous admin behind Access. Treat every network you attach here as granting that level of reach.
- Exposure is minimized: the port is bound to `127.0.0.1` on the host, and ingress goes through Cloudflare Access. Note that code-server itself runs with `--auth none`, so Access (remote) and loopback-only publishing (local) are the entire access control — there is no password fallback.

**If hard host-level isolation from the production stack is the priority**, this is not the strongest option — use [Sysbox](https://github.com/nestybox/sysbox) (unprivileged outer container, host-installed runtime) or a separate VM instead. This repo deliberately trades that for zero host prerequisites and identical local/server behavior.

A reduced-privilege alternative exists for hosts that allow unprivileged user-namespace nesting: replace `privileged: true` with the block below. It is **fragile and host-dependent** (it breaks on kernels and distros that restrict unprivileged user namespaces) — if you switch to it, re-run all acceptance checks.

```yaml
    security_opt:
      - seccomp=unconfined
      - apparmor=unconfined
      - systempaths=unconfined
    cap_add:
      - SYS_ADMIN
    devices:
      - /dev/fuse   # fuse-overlayfs needs it (privileged mode exposes it implicitly)
```

## Run on the VPS

```bash
docker compose -f compose.amd64.yaml up -d --build
```

`compose.amd64.yaml` is the VPS file (`linux/amd64`): it joins the production stack's `meizuno_tunnel` network — bring that stack up first, or this fails with "network meizuno_tunnel declared as external, but could not be found" — and binds the volume to the loop-mounted `/srv/coder-home` (the [disk ceiling](#disk-ceiling-25-gb-enforced)). On a laptop use `compose.arm64.yaml` instead, see [Running on Apple Silicon](#running-on-apple-silicon--arm64-laptop). To use the prebuilt GHCR image instead of building on the server:

```bash
docker compose -f compose.amd64.yaml pull && docker compose -f compose.amd64.yaml up -d
```

**Moving the VPS over from `docker-compose.yml`** (the file's old name). Compose
finds `docker-compose.yml` on its own but not `compose.amd64.yaml`, so every
command now names the file with `-f`. In the deploy directory, with the same
directory name (the project name, and so the container and volume, come from it):

```bash
cd ~/servers/code-server
curl -fsSLO https://raw.githubusercontent.com/Meizuno/Code-Server/main/compose.amd64.yaml
rm docker-compose.yml               # or a bare `docker compose` keeps using it
docker compose -f compose.amd64.yaml pull && docker compose -f compose.amd64.yaml up -d
```

The container is re-created on the same `/srv/coder-home` volume; nothing in
`/home/coder` is lost.

Open http://localhost:8080 — no login prompt (auth is disabled; see [Security posture](#security-posture--read-this-before-deploying)). To update on the server: `git pull`, then re-run the same command.

## Running on Apple Silicon / arm64 (laptop)

The same image runs natively on an M-series MacBook: the image is multi-arch, so
`docker compose pull` fetches the arm64 variant and a local build produces one.
`compose.arm64.yaml` is its own file, not an override: no cloudflared network, a
plain named volume instead of the loop-mounted disk image, laptop-sized limits.

**1. A Docker runtime.** macOS has no Linux kernel, so containers run in a small
Linux VM. Install one of:

- [OrbStack](https://orbstack.dev) (recommended): `brew install orbstack`, start it
  once, then Settings → System → set memory to **10–12 GB** and CPU to **6–8**.
- [Colima](https://github.com/abiosoft/colima): `brew install colima docker docker-compose`,
  then `colima start --cpu 6 --memory 12 --disk 100`. (`--vm-type vz` uses
  Apple's virtualization framework, usually the faster choice on Apple Silicon.)

The VM's size is the real ceiling: the file's limits (6 CPUs / 10 GB) apply
*inside* the VM, so keep them at or below what you gave it.

**2. Run it** from a clone of this repo:

```bash
# prebuilt image from GHCR (arm64 variant is picked automatically)
docker compose -f compose.arm64.yaml pull
docker compose -f compose.arm64.yaml up -d

# or build locally — a native arm64 build, no emulation
docker compose -f compose.arm64.yaml up -d --build
```

**3. Open http://localhost:8080.** Tip: in Chrome, install it as an app (the install
icon in the address bar, or ⋮ → Cast, save and share → *Install*). In its own window, Cmd+W, Cmd+N and Cmd+T
go to the editor instead of closing or opening browser tabs.

**Your code lives in the Docker volume, not in the Mac's file system.** Finder,
Spotlight and Time Machine do not see it, and resetting OrbStack or deleting the
Colima VM deletes it. Back up by pushing to git, or export the whole volume —
code, VS Code settings and extensions, and the inner image store:

```bash
docker compose -f compose.arm64.yaml stop   # a consistent copy
docker run --rm -v code-server_coder-home:/home/coder:ro -v "$PWD":/backup alpine \
  tar czf /backup/coder-home.tgz -C /home/coder .
docker compose -f compose.arm64.yaml start

# restore into a fresh volume
docker run --rm -v code-server_coder-home:/home/coder -v "$PWD":/backup alpine \
  sh -c 'tar xzf /backup/coder-home.tgz -C /home/coder && chown -R 1000:1000 /home/coder'
```

(The file sets the project name to `code-server`, so the volume is always
`code-server_coder-home`, whatever the folder is called.)

**There is no disk cap here.** The 25 GB ceiling is a VPS construct; on a laptop
the volume grows into the VM's disk. The file sets `CODER_HOME_DISK_CHECK=off`
so the entrypoint does not warn about the missing cap on every start. Prune the
inner image store now and then (`docker system df` inside code-server).

**Performance.** A devcontainer here runs four layers deep: the runtime's Linux VM
→ the code-server container → the inner rootless `dockerd` (fuse-overlayfs
storage, slirp4netns networking) → the devcontainer. Editing and running code are
fine; image builds and `npm install`/`pnpm install` in a devcontainer are
noticeably slower than Docker directly on the Mac, mostly from fuse-overlayfs and
slirp4netns. Give the VM enough memory, and prune so the store does not balloon.

**Privilege, on a Mac.** `privileged: true` stays — the inner rootless `dockerd`
needs it — but it reaches only the Linux VM the runtime runs, not macOS. Other
containers in the same runtime share that VM, so the [security
posture](#security-posture--read-this-before-deploying) above still applies to
them. The port stays on loopback, the whole of the access control with `--auth none`.

## Ingress: existing cloudflared tunnel

Do **not** create a new tunnel. Add an ingress rule to the host's existing tunnel config (`/etc/cloudflared/config.yml` or the Zero Trust dashboard), before the catch-all rule:

```yaml
ingress:
  # Only correct when cloudflared runs ON THE HOST (a package/service), where
  # localhost really is the host and the loopback-published port is reachable.
  - hostname: code.<mydomain>
    service: http://localhost:8080
  # ...existing rules...
  - service: http_status:404
```

If `cloudflared` runs as a **container** — as it does in the Meizuno stack —
`http://localhost:8080` is cloudflared's own loopback and never reaches the
host's published port, so the hostname just fails. Point it at the container
name instead and let the two share the `meizuno_tunnel` network (declared in
this repo's `compose.amd64.yaml` and created by the production stack):

```yaml
  - hostname: code.<mydomain>
    service: http://code-server:8080
```

Then restart cloudflared (`sudo systemctl restart cloudflared`) and, if the tunnel is CLI-managed, add the DNS route: `cloudflared tunnel route dns <tunnel> code.<mydomain>`.

**Gate it with Cloudflare Access — BEFORE adding the ingress rule:** in Zero Trust → Access → Applications, add a self-hosted application for `code.<mydomain>` with a policy allowing only your identity (email / IdP group). code-server runs with `--auth none`, so Access is the **only** authentication for this privileged container — a hostname wired without an Access policy is an open IDE with Docker on your VPS.

## Working with devcontainers

Open a project folder in code-server and use the CLI from the integrated terminal:

```bash
devcontainer up --workspace-folder .
devcontainer exec --workspace-folder . -- bash
```

All containers run on the **inner rootless** daemon — invisible to the host.

### Reaching a dev server running in a devcontainer

Publish the port from the devcontainer to the code-server container, then use code-server's built-in proxy:

1. Publish the port, e.g. in `devcontainer.json`:
   ```json
   { "appPort": [3000] }
   ```
   (or `docker run -p 3000:3000 ...` for plain containers). The port is now on the code-server container's localhost.
2. Open it through the proxy:
   - `https://code.<mydomain>/proxy/3000/` — path-rewriting proxy, works for most apps.
   - `https://code.<mydomain>/absproxy/3000/` — for apps that generate absolute paths (e.g. **Vite**, webpack dev server); set the app's base path to `/absproxy/3000/`.

### Disk housekeeping

Inner build layers accumulate in `~/.local/share/docker` on the `coder-home` volume. Periodically run, in the code-server terminal:

```bash
docker image prune -f        # and occasionally: docker system prune
```

`docker image prune -f` only removes **dangling** images. Images that are tagged
but unused are not touched and are usually the bulk of it — `docker system df`
shows them as reclaimable. `docker image prune -af` takes those too, at the cost
of re-pulling.

### Disk ceiling (25 GB, enforced)

The sandbox cannot grow past **25 GB**. It once reached 19 GB — 16 of them the
inner image store — on a 99 GB disk it shares with the production stack, which
is the problem this solves.

Compose has no disk limit and Docker's local volume driver cannot cap a volume
on ext4, so the cap is the **filesystem underneath**: a fixed-size ext4 image,
loop-mounted at `/srv/coder-home`, which the `coder-home` volume binds to. At
the ceiling the sandbox gets `ENOSPC`; the host and production are unaffected.

Set it up once, on the host, with the container stopped. Note that the deploy
directory is not necessarily a clone of this repo — on the VPS it holds only a
copy of the compose file — so fetch the script rather than assuming `git pull`
works there:

```bash
cd ~/servers/code-server            # wherever compose.amd64.yaml lives
docker compose -f compose.amd64.yaml down

tmp=$(mktemp -d)
git clone --depth 1 https://github.com/Meizuno/Code-Server.git "$tmp"
cp "$tmp/compose.amd64.yaml" "$tmp/setup-coder-home.sh" .
chmod +x setup-coder-home.sh

sudo ./setup-coder-home.sh          # 25G; SIZE=40G ./setup-coder-home.sh for more
docker volume rm code-server_coder-home   # see below — the name is prefixed
docker compose -f compose.amd64.yaml up -d
```

**The old volume's name carries the compose project prefix**, so it is
`code-server_coder-home`, not `coder-home`; `docker volume rm coder-home` just
answers `no such volume`. The script detects the real name itself and prints the
exact command to run, so take it from the script's output rather than typing it.
Keep the directory name as it is — the project name is derived from it, and
changing it would point compose at a different volume entirely.

The script is re-runnable, creates the image sparse (host space is consumed only
as it is used), mounts it with `discard` so deletions inside shrink it back, and
adds an `/etc/fstab` entry with `nofail`. Removing the old volume is required,
not optional: compose refuses to reuse a volume whose options changed, so
`up -d` fails until it is gone.

Check the ceiling is live — this should report 25G, not the host disk:

```bash
docker compose -f compose.amd64.yaml exec code-server df -h /home/coder
```

The failure mode is silent and worth knowing: if `/srv/coder-home` is not
mounted, the bind volume falls back to the bare directory on the host root and
the cap disappears without any error. `entrypoint.sh` warns in the container log
when `/home/coder` looks host-sized, which is the signal that the mount is gone.

To resize, stop the container and grow both the image and the filesystem:

```bash
truncate -s 40G /var/lib/coder-home.img
e2fsck -f /var/lib/coder-home.img && resize2fs /var/lib/coder-home.img
```

## AI assistant context (CLAUDE.md)

`CLAUDE.md` describes this environment for the **Claude Code** extension — what's
installed, the inner rootless Docker, the proxy, and the Meizuno ecosystem. It's
baked into the image (`/opt/meizuno/CLAUDE.md`) and the entrypoint copies it to
`/home/coder/CLAUDE.md` on every start, so it sits above every cloned project and
stays current past the `coder-home` volume. Edit the copy in this repo, not the
installed one (it's overwritten on restart). Individual projects keep their own
`CLAUDE.md`.

## CI / image publishing

`.github/workflows/build.yml` builds one multi-arch image — `linux/amd64` for the VPS and `linux/arm64` for Apple Silicon, the latter under QEMU on the amd64 runner — on every push to `main` and on `v*.*.*` tags, pushing it to `ghcr.io/meizuno/code-server` with tags `latest`, `sha-<short-sha>`, and semver (`1.2.3`, `1.2`) on releases. Pull requests build both platforms without pushing, so an arm64 breakage shows up before merge. Auth uses the built-in `GITHUB_TOKEN`; the buildx GHA cache covers both platforms and keeps rebuilds fast.

The code-server version is pinned in the `Dockerfile` (`FROM codercom/code-server:<version>`) and does not move on its own: rebuilding gives the same version. Bump it there deliberately and read the [changelog](https://github.com/coder/code-server/blob/main/CHANGELOG.md) for the range.

## Acceptance checks

On the VPS, start with the command below; on a laptop, use `docker compose -f compose.arm64.yaml up --build` (and skip the disk-ceiling check — there is none).

```bash
docker compose -f compose.amd64.yaml up --build
```

1. The container starts and logs "Inner rootless Docker daemon is ready."
2. http://localhost:8080 shows code-server directly (no login prompt — auth is disabled by design).
3. In the code-server integrated terminal, `docker version` shows **both Client and Server**.
4. The daemon is rootless and non-root:
   ```bash
   docker info -f '{{.SecurityOptions}}'   # includes name=rootless
   ps -o user= -C dockerd                  # prints: coder
   ```
5. `docker run --rm hello-world` succeeds.
6. Building a trivial Dockerfile succeeds:
   ```bash
   mkdir -p /tmp/t && printf 'FROM alpine:3.20\nRUN echo ok\n' > /tmp/t/Dockerfile && docker build /tmp/t
   ```
7. `devcontainer --version` prints a version.
8. Isolation: containers started inside do **not** appear in the host's `docker ps`:
   ```bash
   # inside code-server:
   docker run -d --name iso-test alpine sleep 300
   # on the host:
   docker ps            # shows only "code-server", no iso-test
   ```
9. A dummy HTTP server on port 3000 inside code-server is reachable via the proxy:
   ```bash
   # inside code-server:
   npx http-server -p 3000
   # browser:
   http://localhost:8080/proxy/3000/
   ```
