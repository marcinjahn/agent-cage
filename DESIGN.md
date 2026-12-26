# agent-cage — Design

A sandbox for running **Claude Code with all permissions enabled**
(`--dangerously-skip-permissions`) without endangering the host. Claude may freely
destroy work inside `~/code`, but cannot reach or damage the host OS, dotfiles, SSH/GPG
keys, browser data, or any other home directory content.

This document is the implementation spec. Every decision below was made deliberately;
rationale is included so an implementer understands the _why_ before changing the _what_.

**Status: no open design questions.** Every design choice is decided and recorded below.
The implementer's job is to build, not to decide. Two categories remain, and neither is
an open _design_ question:

- **One config value to fill in:** the GHCR namespace `<YOUR-GH-USER>` (§5/§6).
- **Empirical validation, not decisions:** items in §13 say "verify"/"confirm" — they are
  things to test against the real host (e.g. the exact `formatters_by_ft` set, that
  rootless DinD starts, that `.nvmrc` switching works). The expected outcome is stated;
  only confirmation is pending.

---

## 1. Goal & non-goals

**Goal:** a `claude-cage` command that behaves like normal `claude` but runs inside an
isolated container, with full permissions, while transparently preserving the host
integration the user relies on (settings, sessions, hooks, toolchains, credentials,
notifications, port access, testcontainers).

**Non-goals:**

- Protecting `~/code` from Claude. It is the work area, is rw-mounted, and is assumed to
  be under version control / backed up (the user uses `jj`).
- A general multi-tenant security boundary. This is a single-user developer convenience
  with a _meaningful_ but not airtight isolation boundary (see threat model).

---

## 2. Threat model — what the cage does and does not protect

**Protected (cannot be touched by Claude in the cage):**

- Host OS: `/`, `/etc`, `/usr`, system packages.
- The entire home directory **except** the explicitly mounted paths — dotfiles, SSH/GPG
  keys, browser profiles, `~/.local` (except the one puff dir), etc.
- Root: the cage never runs as root. The outer container runs as uid 1000; the inner
  docker daemon is rootless. A breakout lands as the unprivileged user, never root.

**Deliberately reachable / destroyable (accepted):**

- `~/code` and `~/code-private` (rw, _except_ agent-cage's own checkout) and agent state in
  `~/.claude` (rw, _except_ the host-executed scripts) — see below. The work and the agent
  state.
- `~/tmp`, including Claude Code's scratchpads in `~/tmp/claude-1000` (rw, shared with the
  host at the identical path) — scratch space, deliberately not isolated so ad-hoc files pass
  between host and cage. Anything another host process drops there is readable/writable by
  the cage, and vice versa. The rest of the host's `/tmp` (X11 sockets, browser singleton
  sockets, other programs' scratch files) is **not** visible: the cage's `/tmp` is its own
  (§7).
- Host network services — `--network host` is used (see §10). The cage shares the host
  network namespace, but not the host's **abstract** unix sockets: Landlock keeps it from
  connecting to them (see the closed escape path below).
- A nested Weston window on the desktop, only once the agent asks for one
  (`cage-display start`, §9) — what the user types into it is visible to the cage. While
  that window is up, the FIDO interface of any plugged-in security key is attached into
  the cage too (raw CTAP access, §9; `CAGE_FIDO=0` keeps it out).
- Anything reachable through the **docker sidecar**, bounded to `~/code`, `~/code-private` and `~/tmp`
  (see §8) — all of which the cage can already write.

**Closed escape path — host-executed `~/.claude` scripts (read-only in cage):**
`~/.claude` is mounted rw so sessions/history work, BUT `~/.claude/hooks/`,
`settings.json`, `settings.local.json`, and `statusline-command.sh` are overlaid
**read-only**. These run **on the host** (when you use host Claude), so if the cage could
rewrite them, an injected prompt could plant code that later executes _outside_ the cage
as you. Read-only overlays close that door. (See §7.)

**Closed escape path — agent-cage's own checkout (hidden from the cage):** the wrappers,
brokers and `etc/` assets of this repo run **on the host** on every launch, and the
checkout lives under a work root (`~/code-private/agent-cage`). A cage that could write it
could rewrite its own sandbox: the next launch would run whatever it planted. So the
checkout the wrappers run from (`CAGE_REPO`, resolved from the lib's own location) is
covered by an empty read-only tmpfs in every session, in the docker sidecar (§8) and in
the acli sandbox (§9). The one exception is deliberate and explicit: a session launched
from inside the checkout **with `--mount-cwd`** sees it read-write, for working on
agent-cage itself (the sidecar keeps it hidden even then, being shared by all sessions).
Without the flag, launching from inside it is refused. jj workspaces of the repo kept
elsewhere (`~/code-private/.jj-workspaces/agent-cage`) are ordinary work dirs: the host
doesn't run them, but their jj/git commands need the main checkout and so only work in a
session that sees it.

**Closed escape path — host abstract unix sockets (Landlock-scoped):** abstract sockets
belong to the network namespace, so `--network host` alone would let the cage connect to
every one the host listens on. The prime example is the host's Xwayland: wlroots
compositors (umbriel, sway, …) and niri's `xwayland-satellite` integration all listen
on `@/tmp/.X11-unix/X0` besides the filesystem socket, and the X server admits same-uid
clients (`SI:localuser`). The cage could then read the X clipboard/selections, inject
keystrokes into and capture any Xwayland app (Steam, Electron apps running under X, …).
Hiding the host's `/tmp/.X11-unix` (§7) doesn't help, and SELinux, which would deny it,
is off for the cage (`label=disable`, §7). The image's entrypoint `cage-scope`
(`etc/cage-scope.c`) therefore calls `landlock_restrict_self()` with
`LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET` before exec-ing the command: the whole cage process
tree gets `EPERM` connecting to an abstract socket created outside it, while abstract
sockets created inside the cage keep working. It's compositor-independent and covers any
other host abstract socket too. Details:

- Needs Landlock ABI ≥ 6 (Linux 6.12+, `landlock` in `/sys/kernel/security/lsm`).
  Without it `cage-scope` refuses to start rather than run unprotected.
- Landlock requires `no_new_privs` unless the caller has `CAP_SYS_ADMIN`, and
  `no_new_privs` would break the setuid `sg mitm` behind `mitm-run` (§9). So the wrappers
  pass `--cap-add=SYS_ADMIN --cap-add=SETPCAP`; for the non-root keep-id user podman puts
  them in the ambient set. They add them only when the image has the
  `agent-cage.scope-drops-caps=1` label: an older `cage-scope` would pass them on to the
  agent, and `CAP_SYS_ADMIN` in the container's userns could unmount the read-only
  overlays (§7). The label is read by the same `podman image inspect` that checks the
  image exists, so it adds no launch cost. `cage-scope` restricts itself without `no_new_privs`, drops
  `CAP_SYS_ADMIN` from the bounding set and clears all its capabilities before exec. The
  cage tree is then as before the Landlock change (default bounding set, no caps, setuid
  works), plus the scope. Only PID 1 (`catatonit`, `--init`) keeps the two caps; Landlock
  and the ptrace capability check keep cage processes from touching it. Without the caps
  (an image run by hand) `cage-scope` falls back to `no_new_privs`: still scoped, but
  `sg` fails with `setgid: Operation not permitted`.
- It only covers processes started through the entrypoint. Both wrappers start the cage
  with `podman run IMAGE <cmd>`; nothing `podman exec`s into a cage. A future exec path
  must go through `cage-scope` too, and `--entrypoint` overrides bypass it.
- The docker sidecar needs no scoping: its rootlesskit runs `--net=slirp4netns`, so
  containers started through it (even `--network host`) live in a separate network
  namespace and see none of the host's abstract sockets.

**Accepted — `/proc` unmasked (for cpak):** podman normally hides a few `/proc` entries
(`kcore`, `keys`, `timer_list`, `interrupts`, `acpi`, `scsi`, …) and makes others read-only
(`sys`, `sysrq-trigger`, `irq`, `bus`, `fs`) by mounting over them. The kernel won't mount a
fresh `proc` in a nested pid namespace while any `/proc` path is overmounted, so cpak
(which creates its own namespaces) can't start any package with them in place: `mount:/proc:
... operation not permitted`. The wrappers pass `--security-opt unmask=/proc/*`. In a
rootless cage this mostly removes defense in depth: the root-only entries (`kcore`,
`sysrq-trigger`, `timer_list`, …) are owned by the host's root, which isn't mapped into the
cage, so they stay unreadable; `/proc/sys` writes still need ownership of the sysctl's
namespace, which the host network/IPC/UTS namespaces deny. What becomes visible is
informational: per-IRQ counters in `/proc/interrupts` (`/proc/stat` already exposes them),
ACPI/SCSI info, and the uid's own key descriptions in `/proc/keys`. The `/sys` masks
stay in place, because cpak doesn't need them lifted.

**Accepted risk — secret exfiltration (not mitigated for now):** the cage mounts
credentials (docker/npm/nuget/.NET user secrets/gh/Cloudflare, and the Claude token in
`~/.claude/.credentials.json`) readable by a full-permissions agent, with **open network
egress** (§10). The cage prevents _destruction_ of host data but does **not** prevent an
injected prompt from _reading those secrets and sending them out_. Accepted deliberately
for now; revisit with an egress allowlist and/or a minimal credential set if it becomes a
concern. Mitigation hooks are noted in §10/§7 for when that day comes. acli is the
exception: its OAuth tokens stay in the host keyring and the cage only gets to run
commands through a host broker (§9), so they can't be copied out.

**Explicitly rejected** (do not implement): mounting the host's rootful
`/var/run/docker.sock`, or running the cage `--privileged`. Either reintroduces
root-on-host and defeats the cage.

---

## 3. Decisions summary

| Area                      | Decision                                                                                                                     | Rationale                                                                                                                                                                                                                                     |
| ------------------------- | ---------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Outer runtime             | **Rootless Podman**                                                                                                          | Runs as uid 1000; breakout is unprivileged. `--dangerously-skip-permissions` refuses to run as root anyway.                                                                                                                                   |
| Session model             | **Ephemeral, parallel containers** (`podman run --rm`) from one image                                                        | User runs multiple cage sessions in parallel; no fragile long-lived container.                                                                                                                                                                |
| Durable toolchain         | **Baked into a base image**, rebuilt **daily by GitHub Actions**                                                             | Reproducible; auto-tracks latest Claude + tools.                                                                                                                                                                                              |
| Ad-hoc installs / caches  | **Shared named volumes**                                                                                                     | Persist across sessions and image rebuilds.                                                                                                                                                                                                   |
| Host protection           | **Strict write-allowlist**                                                                                                   | Only `~/code`, `~/.claude`, and cage volumes are writable.                                                                                                                                                                                    |
| Toolchains                | **Fresh install in image** (no host-binary reuse)                                                                            | User's host setup (brew/asdf) is irrelevant; only the tools matter.                                                                                                                                                                           |
| Node versions             | **`fnm`** + per-project `.nvmrc`, versions in a shared volume                                                                | Multiple node versions, auto-selected.                                                                                                                                                                                                        |
| nvim / formatting         | **Mount the user's real `~/.config/nvim` + `~/.local/share/nvim` read-only**                                                 | Formatting hook must behave exactly as on host. Cannot be baked (host-specific, GitHub can't see it).                                                                                                                                         |
| Networking                | **`--network host`** for all sessions                                                                                        | Bidirectional port-forwarding "just works".                                                                                                                                                                                                   |
| Docker for testcontainers | **Single rootless-docker sidecar**, wrapper-managed, bounded to `~/code` + scratch dirs                                      | testcontainers needs real Docker; sidecar is reliable (vs. fragile nested DinD) and keeps the escape surface within the cage's own rw mounts.                                                                                                 |
| Resource limits           | **`--memory=8g --cpus=6 --pids-limit=16384`** per session, all inside `agentcage.slice` (`MemoryHigh=22G`, `CPUQuota=1200%`) | Per-session caps are ceilings, not reservations, so one busy session builds fast while idle ones cost nothing; the shared slice keeps many busy sessions + the sidecar from swamping the host. `limited` is a no-op in-cage via `AGENT_CAGE`. |
| Claude version            | Image ships latest; host and cage share `~/.claude`                                                                          | Daily rebuild keeps them aligned.                                                                                                                                                                                                             |
| Host-executed scripts     | **`~/.claude/hooks`, settings, statusline mounted read-only** (within rw `~/.claude`)                                        | Prevents the cage from poisoning code that later runs on the host (see §2/§7).                                                                                                                                                                |
| Secret exfiltration       | **Accepted for now** (open egress + creds mounted)                                                                           | Cage protects against destruction, not exfiltration; revisit later (§2/§10).                                                                                                                                                                  |
| Version control           | **Commit yes; push via `gh`/https only** (git/jj identity mounted ro, no SSH keys)                                           | Safe default: agent can't push to arbitrary ssh remotes; GitHub https push works via mounted `gh` auth (§7).                                                                                                                                  |
| Extra toolchains          | **dotnet + node only; Dockerfile structured for one-block extension**                                                        | User's primary stack; adding Rust/Python/Go later must be a single documented edit (§5).                                                                                                                                                      |
| Kubernetes access         | **Opt-in (`--kube`) per-launch, minted read-only ServiceAccount tokens, config outside repo**                                | RBAC is server-side, so ro-mounting the real kubeconfig wouldn't restrict writes; per-launch minting avoids an always-on cluster credential (§7a).                                                                                            |
| Timezone                  | **`TZ=Europe/Warsaw` (CET)** in image/env                                                                                    | Timestamps and time-relative reasoning match the user's locale.                                                                                                                                                                               |
| In-cage auto-update       | **Disabled** (`DISABLE_AUTOUPDATER=1`)                                                                                       | Cage Claude version is owned by the image; prevents writes/drift mid-session.                                                                                                                                                                 |
| SELinux                   | **`--security-opt label=disable`** (no `:z`/`:Z` relabel)                                                                    | `:Z` would relabel all ~75 GB of `~/code` and mutate host labels; disable labeling instead.                                                                                                                                                   |

---

## 4. Host facts (the target environment)

These are concrete facts about the host the cage must integrate with. Re-verify at
implementation time; do not hardcode beyond what's noted.

- OS: **Fedora Linux 43**. User `mnj`, **uid/gid 1000**, home `/home/mnj`.
- `docker` (29.x, rootful, socket `root:docker`) and `podman` (5.8) both installed.
  User is in the `docker` group. **Use Podman as the outer runtime.**
- `~/code` (~75 GB) — the work area.
- `~/.claude` + `~/.claude.json` — settings, hooks, sessions, history, credentials,
  MCP config.
- Hooks (in `~/.claude/settings.json`, paths `~/.claude/hooks/*`):
  - `PreToolUse/Bash` → `intercept-build.sh` (needs `jq`; references `rtk` which is
    **absent even on host** — that branch is dormant; and strips a `limited ` prefix).
  - `PostToolUse/Edit|Write` → `format.sh` (runs `nvim --headless … conform.format`,
    then `npx eslint --fix` for JS/TS; honors `CLAUDE_NO_FORMAT`).
  - `Notification` → `notify.sh 'Needs your decision'` (the `Stop` hook sends 'Finished working').
    On the host it posts a notification that focuses the session's terminal window when
    clicked; in the cage it hands the text to the notification broker instead (§9).
  - `WorktreeCreate`/`WorktreeRemove` → scripts. `statusLine` → `statusline-command.sh`.
- Toolchains the cage must provide (host locations are irrelevant — reinstall fresh):
  dotnet, node (multiple, via `.nvmrc`), formatters **csharpier / prettier / stylua /
  eslint**, plus `jq git jj gh acli`. (`gh` is a system binary on host — must be
  installed in the image. `acli` is forwarded to the host's binary, §9.)
- `~/scripts` — used by skills; contains `limited` (a CPU/mem limiter wrapper).
- Symlinks under `~/code` all point into **`~/.local/share/puff/projects/`** (created by
  the user's `puff` tool). That single dir must be readable for symlinks to resolve.
- MCP: one global server of type **http** (remote URL + auth in
  `~/.claude.json`) + 2 project-level. HTTP MCP needs only network + the shared config —
  no local server binary.
- Credentials present: `~/.docker`, `~/.npmrc`, `~/.config/NuGet`, `~/.nuget`,
  `~/.microsoft/usersecrets`, `~/.config/gh`, `~/.config/acli`.
- VCS identity: `~/.gitconfig` and jj config (`~/.config/jj/config.toml`) on host —
  needed in the cage (ro) so commits have correct author. **No SSH keys** are mounted
  (push is via `gh`/https only — see §7).
- Notifications: Wayland session, `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/cage/bus`
  (a per-session filtered proxy of the host session bus, bound to a path outside the
  runtime tmpfs). `notify-send` talks to the host notification daemon through it; only
  `org.freedesktop.Notifications` is reachable (§9). Clickable Claude notifications go through
  a separate host broker at `/run/cage/notify.sock` (§9).
- `XDG_RUNTIME_DIR=/run/user/1000`, backed by a writable `tmpfs` the launcher mounts there
  (the cage has no logind to create it). Required by `fnm`, which keeps its per-shell
  "multishell" symlink under the runtime dir; without it node falls back to the system
  node. The tmpfs is root-owned mode 1777 (podman can't make a tmpfs root user-owned), so
  the bus socket lives at `/run/cage/bus` instead — a tmpfs at `/run/user/1000` hides any
  bind nested inside it.
- GitHub auth: the host stores its token in the OS **keyring** (`gh auth` with keyring
  storage), so `~/.config/gh/hosts.yml` carries no token. The Copilot CLI and `gh` both
  accept a `GH_TOKEN` env var, so the wrapper reads the host token via `gh auth token` and
  forwards it (§7) — this is how Copilot auth is shared into the cage.

---

## 5. The base image

Built by **GitHub Actions, daily**, pushed to GHCR (e.g. `ghcr.io/<YOUR-GH-USER>/agent-cage`).
Host-agnostic — contains nothing host-specific (the host nvim config is mounted at
runtime, see §9).

**Base:** Fedora 43 (must match host so mounted, ABI-sensitive artifacts — the user's
mason-compiled nvim formatters — run correctly).

**Build steps (Dockerfile):**

1. Create user `mnj` with uid/gid **1000**, home `/home/mnj`, login shell `bash`.
2. System packages: `git jq gh libnotify tmux` + nvim (latest upstream release, not Fedora's package) + build basics + fuse-overlayfs
   (for rootless docker) + network tools (ping, dig/nslookup, ip/ss, traceroute,
   mtr, nmap, nc, tcpdump, socat, whois, wget, telnet, lsof). No real `acli`: the
   image ships a shim that runs the host's (§9).
3. **dotnet SDK:** **.NET 10** only. Add more versions later via the extra-toolchains
   block (below) if needed.
4. **node via `fnm`:** install `fnm`; install the **latest LTS** node as the default.
   Per-project versions are installed on demand into a shared volume (§7). Set `FNM_DIR`
   to a volume-backed path. Also install **`pnpm`** (npm global, into a dedicated
   `/opt/pnpm` image-layer prefix so the daily rebuild owns the version); no auth to bake.
   Its store + cache are bind-mounted from the host (§7) — on the same fs as `~/code`,
   so pnpm hardlinks packages into `node_modules` rather than copying.
5. **Formatters:** `csharpier` (`dotnet tool install -g`), `prettier`, `eslint`,
   `stylua`. Place them on PATH. (These must match what the host nvim `conform` config
   invokes; verify the conform config's formatter names at implementation time.)
   **LSP servers (for claude's LSP plugin):** `csharp-ls` (`dotnet tool install -g`)
   and `typescript-language-server` + `typescript` (`npm install -g`). On PATH.
6. **`jj`** (jujutsu) + `git` + **`just`** (command runner) — install latest.
7. **`docker` CLI** (client only — the daemon is the sidecar, §8) so `docker …` and
   testcontainers' client work via `DOCKER_HOST`.
8. **Claude Code** — install latest (native installer or npm global). Pin/record the
   version in an image label for debuggability. Also install the **GitHub Copilot CLI**
   (`@github/copilot` npm global, into a dedicated `/opt/copilot` prefix that is an image
   layer, not the cage volume). No token is baked: the wrapper forwards the host GitHub
   token as `GH_TOKEN` at runtime (§7). Likewise install the **Context7 CLI** (`ctx7` npm
   global, into a dedicated `/opt/ctx7` image-layer prefix); its OAuth tokens are not baked
   but bind-mounted from the host (§7). Likewise install the **Cloudflare CLI** (`cf` npm
   global, into a dedicated `/opt/cf` image-layer prefix); its login is shared with the host
   through the `~/.config/cloudflare` mount (§7). Likewise install the **Playwright CLI**
   (`@playwright/cli` npm global, into a dedicated `/opt/playwright` image-layer prefix) for
   the `playwright-cli` browser-automation skill. The skill's daemon launches the branded
   `chrome` channel by default, so install **Google Chrome** from Google's RPM repo (it pulls
   its own OS libraries); the bundled-browser download is skipped via
   `PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD`. Playwright's own **Firefox** build is installed
   explicitly (`playwright-core install firefox` from the CLI's bundled copy, into the
   default `~/.cache/ms-playwright` image layer) for `--browser=firefox`; its only extra OS
   dependency is `libX11-xcb`. Playwright's **chromium-headless-shell** is installed the same
   way (headless `--browser=chromium`, and plain Playwright scripts' default headless
   Chromium); it needs no OS libraries beyond Chrome's. Playwright's full Chromium and WebKit
   are not installed. **mitmproxy** (`mitmdump`/`mitmproxy`/`mitmweb`, the latest
   standalone release binaries in `/usr/local/bin`) renders flows read from the host's
   mitmweb (§9).
9. **Rootless docker engine** for the sidecar image (may be a _separate_ image — see §8).
10. Set `TZ=Europe/Warsaw` (CET), `DISABLE_AUTOUPDATER=1`, and `COPILOT_AUTO_UPDATE=false`
    (keep the image-owned Copilot version from drifting in-session) as image env.
11. Configure PATH and shell init (`/etc/profile.d` + `BASH_ENV`, see §6/§9) for: fnm,
    dotnet tools, the cage-owned global install prefix (volume), and `~/scripts`.
12. Default working assumptions: non-root, `WORKDIR /home/mnj`.
13. `ENTRYPOINT ["/usr/local/bin/cage-scope"]` (compiled from `etc/cage-scope.c` during
    the build): Landlock-scopes every cage process away from the host's abstract unix
    sockets (§2).

**Toolchain extensibility (explicit requirement):** the image ships **dotnet + node
only**, but adding a language later (Rust, Python, Go, …) must be a **single, clearly
labelled Dockerfile block** — e.g. a `# --- extra toolchains (add here) ---` section
with one self-contained `RUN` per language, so the user edits one place and the daily
rebuild picks it up. Do not scatter toolchain installs.

**GitHub workflow:** `.github/workflows/build.yml`

- `on: schedule: cron daily` + `workflow_dispatch` + `push` (on Dockerfile change).
- Build, tag `latest` + dated tag, push to GHCR.
- The wrapper pulls `latest` (with a periodic/lazy `podman pull`; don't pull on every
  invocation — gate it, e.g. once/day, to keep launches fast).
- **A launch never waits for a download.** When the daily check (a cheap `skopeo` digest
  comparison) finds a newer image, the wrapper says so, starts `podman pull` as a detached
  background job, and runs the session on the cached image. The next launch picks up the
  new one and reports the job's outcome ("using the newer image…", or that it failed, with
  the log in `$XDG_STATE_HOME/agent-cage/pull.log`); launches while it's still running say
  so. A `flock` keeps concurrent launches to one pull. Only `--update` (the user asked for
  the newest image now) and a missing image (first run) pull in the foreground.
- **GHCR auth:** if the image repo is **private**, the host needs `podman login ghcr.io`
  (a PAT with `read:packages`) for the pull to succeed; the README must cover this. A
  public package needs no login. The image is large (dotnet + node + nvim + docker
  client) — daily pulls cost bandwidth; the lazy/gated pull keeps that bounded.

---

## 6. The wrappers (`bin/`)

### `claude-cage` — the primary command

Pseudocode:

```
1. Resolve CWD. If it is $HOME itself, cd to ~/tmp/cage-home (quick, unrelated
   questions; the home dir is never mounted). Require it under a work root
   (/home/mnj/code, /home/mnj/code-private, /home/mnj/triage-issues, /home/mnj/tmp),
   else error with
   guidance — unless --mount-cwd, which binds the cwd in on the fly (§7).
   A cwd inside agent-cage's own checkout is refused without --mount-cwd, work
   root or not: the checkout is hidden from the cage (§2).
2. Ensure base image present (lazy pull of :latest, rate-limited; an update downloads
   in the background while this session runs the cached image — §5).
3. Ensure docker sidecar is up (see §8) — start if missing/unhealthy, else reuse.
4. exec podman run --rm -it \
     --userns=keep-id \
     --network host \
     --security-opt label=disable \   # do NOT relabel ~/code (~75 GB); see §7
     --cap-add=SYS_ADMIN --cap-add=SETPCAP \  # if the image is labelled for it; cage-scope drops them, §2
     --cgroup-parent=agentcage.slice \  # combined cap for all sessions + sidecar; see §3
     --memory=8g --cpus=6 --pids-limit=16384 \  # default per-session caps; see §3 / overridable
     -w "$PWD" \
     <all mounts from §7> \
     <all envs from §6 env list> \
     ghcr.io/<YOUR-GH-USER>/agent-cage:latest \
     claude --dangerously-skip-permissions "$@"
```

Key points:

- **`--userns=keep-id`** maps host uid 1000 ↔ container uid 1000 so files in `~/code`
  keep correct ownership and `$PWD` resolves identically inside.
- **`-w "$PWD"`** starts Claude in the same dir → satisfies "start from cwd" and makes the
  session project-encoding identical to host (→ shared sessions).
- **`--rm`** + parallel invocations = independent parallel sessions.
- Forward extra args (`"$@"`) to `claude`.
- **Launch latency is a feature.** Sessions are often one quick prompt, so everything the
  wrapper does before `exec podman run` is paid on every launch. The budget is a few
  hundred ms (a bare `podman run … true` takes ~0.2 s), which shapes how the steps above
  are done:
  - the sidecar check (step 3) is a single `podman exec` that checks the daemon and reads
    every shared dir's inode at once (each exec costs 0.1–0.2 s);
  - the per-session brokers (§9) are all launched first and waited for together, polling
    every 20 ms;
  - the gcloud token (§7) is cached and refreshed in the background, overlapping the
    sidecar check, instead of running gcloud (~1 s) on every launch.

**Environment passed in (`--env`):**

- `AGENT_CAGE=1` — the cage marker (see §11).
- `AGENT_CAGE_HOST_PID` — the wrapper's host pid, which is also the pid of `podman run`
  after the exec. The container's own processes hang off conmon, so this is the only host
  pid under the terminal window that a session can name. Host-side tools walk up from it
  to find the session's window (the session board does; the notification broker gets the
  same pid as an argument, see §9).
- `DOCKER_HOST=unix:///sock/docker.sock` — points at the sidecar (see §8).
- `CLAUDE_NO_FORMAT`, `CLAUDE_BYPASS_BUILD_SUMMARY` and any other relevant `CLAUDE_*` —
  forwarded from the host environment so they keep working.
- `GH_TOKEN` — the host GitHub token read via `gh auth token` (the host keeps it in the
  keyring, not a file), forwarded so the Copilot CLI and `gh` are authenticated (see §7).
  Passed by name so the value stays out of podman's argv; skipped if gh is logged out.
- `DBUS_SESSION_BUS_ADDRESS=unix:path=/run/cage/bus` — for `notify-send` (see §9). Set only
  when the filtered bus proxy started; otherwise the cage has no bus address.
- `XDG_RUNTIME_DIR=/run/user/1000` — a writable tmpfs the launcher mounts; needed by `fnm`
  (see §9), not just notifications.
- `TZ=Europe/Warsaw`, `DISABLE_AUTOUPDATER=1` — also set in the image; listed here so the
  wrapper can override if needed.
- PATH-affecting vars (`FNM_DIR`, dotnet tool path, cage global prefix) — preferably set
  in image profile rather than per-invocation.

### `cage` — utility command

- `cage` (no args) → drop into an interactive bash shell in a fresh cage container (same
  mounts/flags) for installing/inspecting tools.
- `cage docker {status|stop|reset}` → inspect/stop/recreate the sidecar (rarely needed;
  day-to-day the sidecar is invisible).

### Container record

A host-side tool can find a session's container and its control group without running podman:
the wrappers leave a small record of each cage they start. The docker sidecar gets none.

- **Place:** `$XDG_RUNTIME_DIR/agent-cage/container-<wrapper pid>.json`, mode `0600`, one JSON
  object in UTF-8 of at most 4096 bytes. There is no `/tmp` fallback. The wrapper's pid is
  also podman's, because the wrapper ends in `exec podman run`.

  ```json
  {
    "version": 1,
    "wrapperPid": 48211,
    "wrapperStartTicks": 1234567,
    "containerId": "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0",
    "cgroupPath": "/user.slice/user-1000.slice/user@1000.service/agentcage.slice/libpod-0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0.scope"
  }
  ```

  | Field               | Meaning                                                                         |
  | ------------------- | ------------------------------------------------------------------------------- |
  | `version`           | version of this format                                                          |
  | `wrapperPid`        | the wrapper's pid, the same number as in the file's name                        |
  | `wrapperStartTicks` | field 22 of `/proc/<pid>/stat` (clock ticks since boot), which `exec` keeps     |
  | `containerId`       | the full container id, 64 lowercase hexadecimal digits                          |
  | `cgroupPath`        | podman's `State.CgroupPath` as printed, starting with `/`, from the cgroup root |

- **Versions:** a reader takes only a version it knows and ignores fields it does not know.
  A field may be added without a new version; the version is raised when a field's meaning
  changes.
- **How it is made:** the wrapper adds `--cidfile …/container-<wrapper pid>.cid` to
  `podman run` and starts `bin/_cage-container-record` (python3), detached. The cid file is
  internal, not part of the format. The path is asked from podman rather than put together
  from the id, because the slice can be left out and the name depends on podman's cgroup
  manager.
- **When:** the helper reads the cid file every 0.5 s, waiting with no time limit while it is
  missing, empty or a partial id (1 to 63 lowercase hexadecimal digits); any other content
  that is not a full id means no record. It then asks podman, one call lasting at most 5 s,
  and tries again for at most 30 s in all. A launch never waits for the record and does not
  fail because of it.
- **Clean-up:** once the wrapper is gone, the helper removes the record only if it can be read
  and its `wrapperStartTicks` is the helper's own number, so a late helper never deletes a
  newer wrapper's record. It removes the cid file only if no process at all has the wrapper's
  pid; if the pid is in use again, the file stays. podman normally removes the cid file
  itself, together with the container.
- **Stale records:** a killed helper leaves the record until logout, reboot, or a wrapper
  with the same pid. A reader compares `wrapperStartTicks` with the process's own. When the
  container has ended, the cgroup's directory is gone.
- **Not forgeable from a cage:** `$XDG_RUNTIME_DIR/agent-cage/` is never mounted into a cage
  (only single sockets and the display directory are), so a cage cannot write a record that
  names another container. Known limit: a cage started with `--mount-cwd` from inside the
  runtime directory.
- **One limit for a launch:** if the runtime directory fills up between the wrapper's check
  and podman's write of the cid file, that `podman run` can fail. `CAGE_CONTAINER_RECORD=0`
  avoids it.

---

## 7. Mounts & volumes

### Bind mounts (host → container, identical paths)

| Host path                                        | Container path               | Mode   | Purpose                                                                  |
| ------------------------------------------------ | ---------------------------- | ------ | ------------------------------------------------------------------------ |
| `~/tmp`                                          | same                         | **rw** | shared scratch dir between host and cage, incl. Claude's scratchpads     |
| `~/code`                                         | `/home/mnj/code`             | **rw** | the work                                                                 |
| `~/code-private`                                 | same                         | **rw** | personal projects, a work root like `~/code`                             |
| (empty tmpfs)                                    | `<repo>`                     | ro     | hides agent-cage's own checkout; absent with `--mount-cwd` from it (§2)  |
| `~/.claude`                                      | `/home/mnj/.claude`          | **rw** | sessions, history, creds — but with ro overlays below                    |
| `~/.claude/hooks`                                | same                         | **ro** | host-executed; ro prevents host-escape poisoning (§2)                    |
| `~/.claude/settings.json`                        | same (file)                  | **ro** | host-executed hook/statusline config; ro (§2)                            |
| `~/.claude/settings.local.json`                  | same (file)                  | **ro** | as above                                                                 |
| `~/.claude/statusline-command.sh`                | same (file)                  | **ro** | host-executed; ro (§2)                                                   |
| `~/.claude.json`                                 | same                         | **rw** | MCP + project config                                                     |
| `~/.gitconfig`                                   | same (file)                  | ro     | commit author identity                                                   |
| `~/.gitconfig-code`                              | same (file)                  | ro     | `includeIf` for `~/code/` repos (excludesfile override)                  |
| `~/.gitignore`                                   | same (file)                  | ro     | global excludesfile (`~/.gitconfig`)                                     |
| `~/.gitignore-code`                              | same (file)                  | ro     | global excludesfile for `~/code/` repos                                  |
| `~/.config/jj`                                   | same                         | **rw** | jj per-repo trust cache (`repos/`) — user-owned parent                   |
| `~/.config/jj/config.toml`                       | same (file)                  | ro     | jj identity (nested ro over the rw dir above)                            |
| `~/scripts`                                      | same                         | ro     | skills' scripts; provides `limited` (put on PATH)                        |
| `~/.config/nvim`                                 | same                         | ro     | formatting hook — exact nvim config (§9)                                 |
| `~/.local/share/nvim`                            | same                         | ro     | nvim plugins + mason-installed formatters (§9)                           |
| `~/.local/share/puff/projects`                   | same                         | ro     | resolves all puff symlinks under `~/code`                                |
| `~/.docker/config.json`                          | same (file)                  | ro     | registry auth (GCR rewritten to a baked token — below)                   |
| `~/.npmrc`                                       | same (file)                  | ro     | npm auth                                                                 |
| `~/.config/NuGet`                                | same                         | ro     | nuget sources/auth                                                       |
| `~/.microsoft/usersecrets`                       | same                         | ro     | .NET development user secrets                                            |
| `~/.nuget/packages`                              | same                         | **rw** | shared restore cache — reuse host-downloaded packages                    |
| `~/.local/share/pnpm/store`                      | same                         | **rw** | shared pnpm store — same fs as `~/code` so hardlinks work                |
| `~/.cache/pnpm`                                  | same                         | **rw** | pnpm metadata cache                                                      |
| `~/.config/gh`                                   | same                         | ro     | gh auth (also enables GitHub https push — §7 VCS note)                   |
| `~/.context7/credentials.json`                   | same (file)                  | ro     | Context7 CLI (`ctx7`) OAuth tokens                                       |
| `~/.config/cloudflare`                           | same                         | **rw** | Cloudflare CLI (`cf`) login + profiles, shared with the host (below)     |
| `<repo>/etc/cage-claude.md`                      | `/etc/claude-code/CLAUDE.md` | ro     | cage-only agent instructions (managed CLAUDE.md, §8)                     |
| `$XDG_RUNTIME_DIR/agent-cage/dbus-<pid>.sock`    | `/run/cage/bus`              | ro     | filtered session bus, Notifications only (§9; outside the runtime tmpfs) |
| `$XDG_RUNTIME_DIR/agent-cage/notify-<pid>.sock`  | `/run/cage/notify.sock`      | ro     | notification broker: posts on the host, click focuses the session (§9)   |
| `$XDG_RUNTIME_DIR/agent-cage/clip-<pid>.sock`    | `/run/cage/clipboard.sock`   | ro     | image-only clipboard broker (§9)                                         |
| `$XDG_RUNTIME_DIR/agent-cage/acli-<pid>.sock`    | `/run/cage/acli.sock`        | ro     | acli broker: runs the host's acli, tokens stay in its keyring (§9)       |
| `$XDG_RUNTIME_DIR/agent-cage/secret-<pid>.sock`  | `/run/cage/secret.sock`      | ro     | keyring broker: the Cloudflare CLI's keyring items only (§9)             |
| `$XDG_RUNTIME_DIR/agent-cage/display-<pid>.sock` | `/run/cage/display.sock`     | ro     | on-demand nested display broker (§9; only when `weston` is installed)    |
| `$XDG_RUNTIME_DIR/agent-cage/display-<pid>/`     | `/run/cage/display`          | ro     | nested Weston's runtime dir: holds only its `wayland-0` socket (§9)      |

The two `container-<pid>` files in `$XDG_RUNTIME_DIR/agent-cage/` are not mounted (§6).

**`/tmp`:** nothing from the host's `/tmp` is shared. The cage's `/tmp` is the image's own
directory (root-owned, mode 1777) in the `--rm` container's writable layer: private to the
session, discarded with it, and backed by disk rather than a memory-charged tmpfs. Claude
Code's scratchpads, which would default to `/tmp/claude-<uid>`, are moved to
`~/tmp/claude-<uid>` with `CLAUDE_CODE_TMPDIR=~/tmp` so they stay shared with the host (and
the docker sidecar, §8) at the identical path. They used to be a bind of the host's
`/tmp/claude-<uid>`, but the host's `/tmp` is a tmpfs: agent scratch (build outputs,
screenshots, clones; easily 10+ GB) sat in RAM and pushed the host into swap. Sharing all
of the host's `/tmp` used to expose its X11 socket directory, Chrome's `SingletonSocket`
(which can make the host browser open URLs) and other programs' sockets.

**SELinux:** use `--security-opt label=disable` (§6) rather than `:z`/`:Z` mount flags —
`:Z` would relabel the entire ~75 GB `~/code` tree and mutate host labels. Do not relabel.

**Cloudflare CLI (`cf`):** `~/.config/cloudflare` is mounted whole and **rw**, unlike the
other credentials. cf keeps its OAuth login there (`config/<profile>.*`) next to the
profile-to-directory bindings and its preferences, and rewrites the login file on every
token refresh. A read-only or container-private copy would drift from the host's and
leave one side with a stale refresh token, so host and cages share the one dir; a login
made on either side is seen by the other, and directory bindings apply in both since
`~/code` sits at the same path. By default cf encrypts the login file with a key it keeps
in the OS keyring, through `secret-tool`. The cage gets that key, and only that, through
the keyring broker (§9), so the host login stays in the keyring and nothing is kept in
plaintext. A broker running cf itself on the host, like acli's, would keep the tokens out
of the cage, but cf has to run inside it: `cf dev`, `cf build` and `cf deploy` work on the
project tree with the cage's toolchain and ports.

**Version control:** git/jj identity is mounted ro so commits have the right author. **No
SSH keys / ssh-agent** are forwarded, so non-GitHub ssh-remote pushes won't work — this is
the intended safe default. Pushing to **GitHub works over https** via the forwarded
`GH_TOKEN` (the gh config is mounted but the token itself lives in the host keyring — see
"GitHub auth" in §4 and the `--env` list in §6). Because most repos use `git@github.com:`
remotes, the wrapper injects cage-only git config (via `GIT_CONFIG_*` env, not the ro host
`.gitconfig`) that rewrites GitHub SSH URLs to https (`url.…insteadOf`) and sets
`credential.https://github.com.helper = !gh auth git-credential`, so the forwarded token
authenticates the push. This reuses the already-accepted `GH_TOKEN` (no new secret, §2),
stays scoped to github.com, and leaves the host using SSH. `jj` inherits it because
`git.subprocess=true` shells out to the `git` binary. For non-GitHub ssh remotes, push from
the host.

**GCR / Artifact Registry auth (testcontainers):** the host `~/.docker/config.json`
delegates GCR / Artifact Registry hosts to the `gcloud` credential helper, which can't run
in the cage — gcloud isn't installed and its refresh token is a long-lived secret we won't
mount (§2). Instead, mirroring `GH_TOKEN`, the wrapper mints a short-lived OAuth access
token on the host (`gcloud auth print-access-token`) and bakes it into a generated config
as a static `auths` entry for each gcloud-helper host, dropping those `credHelpers`. That
generated file (not the host one) is mounted ro, so testcontainers can pull private images
(e.g. `europe-docker.pkg.dev/.../mongo:8`). The token expires in ~1h, but the sidecar
caches the image after the first pull, so a launch-time token suffices. Falls back to the
untouched host config when gcloud/jq/the token aren't available. gcloud takes ~1 s, so the
token is cached in `$XDG_STATE_HOME/agent-cage/gcloud-token` (0600): reused for 45 min
(a session always starts with ≥15 min left), and a failed mint is cached as an empty file
for 15 min so a logged-out gcloud doesn't slow every launch. A stale cache is refreshed in
the background while the sidecar is checked (§6).

**Future exfil mitigation hook:** to later reduce the credential blast radius (§2), drop
the rarely-needed cred mounts and/or pair with an egress allowlist (§10).

Notes:

- Mount **config files**, not whole dirs, for tools that also write caches (npm),
  so the cache lands in a container-private/volume path and the tool still works.
- nvim writable state (`~/.local/state/nvim`: shada, swap, lazy-lock) must be redirected
  to a writable location (tmpfs or volume) since the config/data mounts are ro (§9).

### Kubernetes access (opt-in, read-only, §7a)

**Problem:** the host kubeconfig for `mnj`'s clusters grants read-write RBAC. Unlike the
other credentials in this table, kubectl's permissions are enforced **server-side** by the
API server, not by the client — so mounting the real kubeconfig read-only (as a file) would
only stop it from being _edited_, not restrict what `kubectl` can _do_ against the cluster.
A client-side verb-allowlist wrapper would be bypassable by anything with the raw token
(direct API calls), which doesn't meet the bar for a credential this cage otherwise treats
carefully.

**Decision:** mint a short-lived token, server-side scoped to read-only, per launch —
mirroring the GCR access-token pattern above (mint on the host, bake into a generated
config, never mount the ambient credential). Concretely:

- **Cluster-side, one-time, per cluster:** a dedicated ServiceAccount (`cage-viewer`, in a
  `agent-cage` namespace) bound via ClusterRoleBinding to the built-in **`view`**
  ClusterRole — read (`get`/`list`/`watch`) on most resources, explicitly excluding Secrets,
  and no write verbs. Requires cluster-admin-ish rights (`create serviceaccounts` +
  `create clusterrolebindings`) to set up; not self-service on every cluster (verified: of
  8 clusters checked, only 2 — `hotels-ci-gcp-context`, `hotels-pro-gcp-context` — allow it
  without platform-team help; the rest are deliberately left unconfigured for now).
- **Host-side config, outside this repo:** `~/.config/agent-cage/kube-contexts` (XDG config
  dir, not checked in — which clusters to expose is host-specific and may include
  cluster/namespace/SA names that shouldn't live in a public repo). One context name per
  line; namespace/SA default to `agent-cage`/`cage-viewer`.
- **Per-launch, only when `--kube` is passed:** `_cage_kube_config` (`bin/_cage-lib.sh`)
  reads that file and, for each listed context, runs
  `kubectl create token <sa> -n <ns> --duration <CAGE_KUBE_TOKEN_TTL>` (default `1h`) against
  the host's real (read-write) kubeconfig — which can mint tokens for a ServiceAccount it can
  read even where it can't bind roles. It then builds the generated kubeconfig **from
  scratch**, entry by entry (`kubectl config set-cluster/set-credentials/set-context`),
  pulling only two non-secret fields from the host context (the API server URL and its CA
  cert) and using the freshly minted token as the sole auth. The host context's own auth
  block (cert, `gke-gcloud-auth-plugin`, …) is never read into, or copied through, the
  generated file — there's nothing to strip because nothing but those two fields was ever
  pulled from the host in the first place. That generated file is mounted read-only at
  `~/.kube/config`. Without `--kube`, `_cage_kube_config` returns immediately: no token is
  minted and no kubeconfig exists in the cage at all — kubectl access is opt-in per session,
  not ambient.
- No `gke-gcloud-auth-plugin`/`gcloud` is needed **inside** the cage: the generated
  kubeconfig uses plain bearer-token auth, resolved entirely on the host before the token is
  baked in.

### Named volumes (persist across sessions and image rebuilds)

| Volume             | Mounted at                          | Purpose                                                |
| ------------------ | ----------------------------------- | ------------------------------------------------------ |
| fnm node versions  | `$FNM_DIR`                          | installed node versions, shared across sessions        |
| npm cache          | `~/.npm`                            | npm cache                                              |
| cage global prefix | e.g. `/opt/cage` (on PATH)          | ad-hoc `npm i -g` / `dotnet tool install -g`           |
| nvim state         | `~/.local/state/nvim`               | writable nvim runtime state                            |
| nvim cache         | `~/.cache/nvim`                     | compiled-Lua cache, so headless formatting starts warm |
| pip cache          | `~/.cache/pip`                      | pip download cache                                     |
| dotnet home        | `~/.dotnet`                         | first-run state, workload manifests                    |
| NuGet HTTP cache   | `~/.local/share/NuGet`              | feed metadata, so restores don't re-query feeds        |
| cargo registry/git | `~/.cargo/registry`, `~/.cargo/git` | crate index + sources                                  |
| Maven repo         | `~/.m2/repository`                  | downloaded artifacts                                   |
| Gradle home        | `~/.gradle`                         | wrapper distributions + dependency cache               |
| cpak store         | `~/.local/share/cpak`               | installed cpak packages, OCI layers, app state         |

These caches are volumes rather than binds of the host's own caches: they hold code that
host builds would later run, so a shared rw bind would let the cage plant code outside it.
Only chosen subdirs of `~/.cache` are covered, because the image bakes Copilot's binary into
`~/.cache/copilot`, which a whole-directory volume would freeze at its first copy.

The cpak store is a volume for a different reason: cpak runs each package on OverlayFS with
its upperdir inside the store, and overlay can't use the cage's own overlay root as an
upperdir. A volume sits on the host filesystem, so it works. The cage's `/tmp` is on that
overlay root too, so `cpak doctor` reports `rootless OverlayFS` as failed because it tests in
`$TMPDIR`. Packages still run. `TMPDIR=~/tmp cpak doctor` gives the real result.

---

## 8. Docker sidecar (testcontainers)

**Why:** testcontainers requires real Docker (its Podman support is unreliable). A
nested rootless docker-in-docker inside each session proved too fragile to recommend, so
a single shared **rootless-docker sidecar** is used instead. It is the more reliable
design and keeps the escape surface bounded.

**Container:** named `agent-cage-docker`, long-lived, started/managed entirely by the
wrapper. Image: **start with the official `docker:dind-rootless`** image — only build a
custom rootless-dockerd image if a concrete gap appears (document the reason if so). Runs
as uid 1000.

**Privilege lifts (under rootless Podman) — required, and NOT a host-root hole.** The
original plan (`--device /dev/fuse` + fuse-overlayfs, no privilege lifts) does not work: the
daemon comes up healthy, but every container it tries to launch dies with
`error mounting "proc"/"sysfs" … operation not permitted`. Rootless Podman masks paths and
drops capabilities on the sidecar, and a nested rootless dockerd cannot mount fresh `/proc`
and `/sys` for its containers under those restrictions. The sidecar therefore runs
`--privileged` (plus `label=disable`); the à-la-carte lifts (`--cap-add=all`,
seccomp/apparmor unconfined, `unmask=all`) are not enough — the nested sysfs mount still
gets EPERM. Crucially, because the sidecar is launched by **rootless** Podman, this stays
entirely inside the user's namespace (uid 1000 + the unprivileged subuid block) — it does
**not** reintroduce root-on-host. (Distinct from the §2 rejection, which concerns _rootful_
privilege for the cage sessions.)

**Host devices.** On rootless Podman, `--privileged` also bind-mounts every host device node
into the sidecar, one bind per node, snapshotted at creation. The nested rootless runc
re-binds each of them into every _privileged_ container it launches, which fails for
group-owned nodes (`/dev/bus/usb/*`,
[containers/podman#4900](https://github.com/containers/podman/issues/4900)) and for nodes
unplugged since (a dock or monitor re-plug recreates `/dev/drm_dp_aux*`) —
`error creating device nodes: mount src=/dev/… no such file or directory`. Three layers:

- The wrapper masks every host device the sidecar doesn't need (`_cage_sidecar_dev_masks`;
  it needs none).
- A mask only lives as long as its host node: unlinking a file detaches every mount stacked
  on it in other mount namespaces, so an unplug strips the mask and leaves a bind to a
  deleted inode (`…//deleted` in mountinfo). The per-launch check spots those and the
  wrapper unmounts them inside the sidecar in place — a recreate would kill other sessions'
  running test containers.
- Sessions get `TESTCONTAINERS_RYUK_CONTAINER_PRIVILEGED=false` (.NET/Java) and
  `TESTCONTAINERS_RYUK_PRIVILEGED=false` (Node). Ryuk defaults to privileged but only needs
  the socket, so testcontainers keeps working after an unplug even before the next launch.

Storage uses the native `overlayfs` driver; `CAGE_SIDECAR_STORAGE` can still force `vfs`.

**Subordinate-id map — required for `keep-id`.** The sidecar uses `--userns=keep-id` so the
daemon's socket is owned by the host uid (1000) and cage sessions can use it. But `keep-id`
maps only the host's single 65536-id subuid block into the container, while the stock image
ships `rootless:100000:65536` — out of range. The inner rootlesskit's `newuidmap` then fails
(`write to uid_map failed: Operation not permitted`) and dockerd never starts. The wrapper
mounts `etc/sidecar-subid` (`rootless:1001:64535`, fitted to the keep-id window) over
`/etc/subuid` and `/etc/subgid` to fix this.

**Lifecycle (wrapper-owned — user never manages it):**

- `claude-cage` checks `podman container exists agent-cage-docker` and health; starts it
  with `podman run -d` if absent/unhealthy, reuses otherwise.
- It stays running and is shared by all parallel sessions (one warm daemon, one shared
  image cache — re-pulls avoided across sessions).

**Socket sharing:** the sidecar's `dockerd` listens on a unix socket placed in a shared
named volume mounted at `/sock` in both the sidecar and every cage session. Sessions get
`DOCKER_HOST=unix:///sock/docker.sock`.

**Safety (critical):** the sidecar mounts **only `~/code`, `~/code-private` and `~/tmp`** (rw, at the identical paths; `CAGE_SIDECAR_SHARED_DIRS`) — required
so `docker run -v` / testcontainers binds referencing those paths resolve inside the
daemon's filesystem (a `-v` source anywhere else silently becomes an empty dir there).
`~/tmp` (which also holds Claude Code's scratchpads, `~/tmp/claude-<uid>`) is included so
temp files for containers needn't be dropped into `~/code`. All are already rw in the cage, and root
in a nested container maps to uid 1000, so a docker bind-mount escape reaches nothing the
cage can't already write. Do **not** give the sidecar broader mounts (in particular not all
of `/tmp`: the sidecar keeps its own rootlesskit state there). agent-cage's own checkout
is covered by an empty read-only tmpfs here as well (§2), for every session: a `-v` source
inside it resolves to an empty dir.

The wrapper creates these dirs before starting the sidecar and, on every launch, compares
their inodes with the sidecar's view. A sidecar missing one (created before it was added),
holding a detached copy (the host dir was deleted and recreated) or still exposing
agent-cage's checkout is recreated.

**Agent instructions:** cage sessions get `etc/cage-claude.md` mounted read-only as Claude
Code's managed `/etc/claude-code/CLAUDE.md`, which is loaded on top of the user's own
CLAUDE.md. `~/.claude` is shared with the host, so cage-only notes (most importantly the
sidecar's mount boundary above) can't go there. Keep it short — only what an agent would
otherwise get wrong. The source sits in the rw `~/code`, so a cage agent could edit it;
accepted, since it's instructions, not host-executed code.

**Networking:** sidecar on host network so testcontainers' random mapped ports are
reachable from the (also host-networked) cage sessions. The only `TESTCONTAINERS_*`
defaults are the unprivileged-Ryuk ones above.

**Disk growth & cleanup:** the shared daemon accumulates pulled images, stopped test
containers, volumes, and networks over time (especially if Ryuk fails to reap). The
sidecar's docker data lives on a dedicated named volume. `cage docker reset` recreates the
sidecar (prunes everything); document running it periodically, and rely on Ryuk for
per-test cleanup. Reset deletes only the data volume: the sock volume is mounted by running
sessions (`podman volume rm -f` would remove them), and they reconnect to the new daemon's
socket in it. Podman drops a volume's record before deleting its files, so a failed delete
leaves a dir that a same-named re-created volume silently reuses — chowned to the sidecar's
root, which leaves dockerd unable to start ("need writable HOME"). Reset therefore removes
the volume's store dir itself if it lingers and refuses to start the sidecar on top of it.

---

## 9. Formatting hook & nvim

The shared hook `~/.claude/hooks/format.sh` runs
`nvim --headless <file> +"lua require('conform').format(...)" +wq` and then
`npx eslint --fix` for JS/TS. To make it behave **exactly** as on the host:

- Mount the user's real **`~/.config/nvim` (ro)** and **`~/.local/share/nvim` (ro)** (lazy
  plugins + mason-installed formatters). Fedora-43 base ⇒ mason's compiled binaries run.
- Redirect nvim's writable state to a volume/tmpfs (`~/.local/state/nvim`), since config
  - data are ro and nvim writes shada/lazy-lock at runtime.
- Formatter resolution order on PATH: **mounted mason (`~/.local/share/nvim/mason/bin`)
  is primary** so the cage uses the exact same formatter binaries/versions as the host;
  the image-installed formatters (§5) are the **fallback** (and serve non-nvim callers
  like `npx eslint`). Put mason bin **ahead of** the image formatters on PATH. (Confirm
  the conform config's `formatters_by_ft` set — known: csharpier, prettier, stylua.)
- `npx eslint` requires node — provided by fnm.

These mounts are deliberately **not** baked into the GitHub image: GitHub runners can't
see the user's nvim config, and a runtime mount stays current automatically when the user
edits their nvim setup.

### Missing-tool notifier

`etc/cage-env.sh` defines a `command_not_found_handle` so that when Claude tries to run a
tool the image doesn't provide, the user gets a host desktop notification (`notify-send`
over the filtered session bus, same path as the `Notification` hook above) —
the cue to add that tool to the `Dockerfile` and let the daily rebuild bake it in. It
fires only on an actual exec attempt, not on `command -v`/`type` probes, so it tracks real
use rather than availability checks; it still returns 127 so normal "command not found"
semantics are preserved. Only bare tool names notify (paths and local scripts are skipped),
and a marker dir in the container-private `/run/user/1000` tmpfs (fresh each `--rm` launch)
dedupes to one notification per tool per session. The handler is defined **before** the file's
idempotency guard so it's present even in nested shells that short-circuit it.

### Notifications (filtered session bus)

Handing the cage the raw host session bus is a sandbox escape (the user systemd manager
will start a transient unit with an arbitrary `ExecStart`), and the `ro` bind only protects
the socket inode, not the messages. Instead:

- The wrapper starts a per-session **host proxy** (`bin/_cage-dbus-proxy`, wrapping
  `xdg-dbus-proxy`) on a unix socket under `$XDG_RUNTIME_DIR/agent-cage/`, mounted at
  `/run/cage/bus`. `xdg-dbus-proxy` can't watch a pid, so the script supervises it and
  removes the socket when the wrapper's pid (which `exec`s into podman) or the proxy dies.
- Allowlist: a single rule, `--call=org.freedesktop.Notifications=org.freedesktop.Notifications.*@/org/freedesktop/Notifications`.
  `notify-send` (libnotify) only needs `Notify`, `GetServerInformation`, `GetCapabilities`
  and `CloseNotification`. Service activation, systemd1, Secret Service, portals and every
  other name are denied by the proxy's built-in bus-driver filter.
- Why `--call`, not `--talk`: the proxy applies a well-known name's policy to the owner's
  unique name too, and the notification daemon's connection often owns other names and
  objects (e.g. `org.kde.StatusNotifierWatcher`, shell/compositor interfaces). `--talk`
  would open every interface on that connection; `--call` limits it to one interface on
  one path even when the cage addresses the unique name.
- No `--broadcast`: the daemon emits `ActionInvoked`, `NotificationReplied` and
  `ActivationToken` signals; allowing them would leak other apps' notification actions
  and inline-reply text. Consequence: `notify-send --wait` / click actions don't work over
  this bus — the notification broker below covers the Claude hooks.
- Fail closed: if `xdg-dbus-proxy` is missing or doesn't come up, the launcher warns and
  the session starts with no bus mounted and no `DBUS_SESSION_BUS_ADDRESS` (notifications
  disabled), never the raw bus.
- `CAGE_DBUS_LOG=1` on the host makes the proxy log (`--log`) to
  `$XDG_RUNTIME_DIR/agent-cage/dbus-<pid>.log`.

### Clickable notifications (notification broker)

The user's `Notification`/`Stop` hooks (`~/.claude/hooks/notify.sh`) post notifications that
focus the session's terminal window when clicked. That needs the `ActionInvoked` signal
(withheld from the filtered bus, above) and the host compositor's IPC (never exposed to the
cage). So:

- The wrapper starts a per-session **host broker** (`bin/_cage-notify-broker`, python3)
  on a unix socket under `$XDG_RUNTIME_DIR/agent-cage/`, mounted at `/run/cage/notify.sock`.
  `notify.sh` sends it one JSON line, `{"summary": …, "body": …}`, when that socket
  exists, and falls back to a plain `notify-send` over the filtered bus otherwise.
- The broker posts the notification on the host with `notify-send --action=default=Focus
  --wait` and, on a click, focuses the compositor window whose pid is the wrapper's (which
  `exec`s into podman) or one of its ancestors — the terminal the session was launched
  from. It resolves the window per notification, so launches pay nothing for it.
  Compositors: umbriel (`UMBRIEL_SOCKET`) and niri (`NIRI_SOCKET`); elsewhere, or when no
  window matches, notifications are posted without a click action.
- The cage controls only the text: control characters are stripped, summary/body are
  length-capped and passed as argv. Which window gets focused is decided host-side. At most
  16 notifications wait for a click at once; past that they're posted unclickable, so the
  cage can't pile up host processes.
- Exits with the session (watched pid gone), stopping its pending `notify-send --wait`
  processes; notifications still on screen then just stop reacting to clicks.

### Clipboard image paste

On Linux, Claude Code pastes images (Ctrl+V) by shelling out to `xclip … || wl-paste -l` /
`wl-paste --type image/png`. Mounting the host Wayland socket would make that work, but it
would also hand the cage the **whole** clipboard — including copied passwords and tokens —
plus a general compositor connection. Instead:

- The wrapper starts a per-session **host broker** (`bin/_cage-clip-broker`, python3) on a
  `0600` unix socket under `$XDG_RUNTIME_DIR/agent-cage/`, mounted at
  `/run/cage/clipboard.sock`. It reads the host clipboard with `wl-paste` (or `xclip` on X11)
  but only ever lists or returns `image/(png|jpeg|jpg|gif|webp|bmp)`; text requests get
  nothing. It watches the wrapper's pid (which `exec`s into podman) and exits, removing the
  socket, when the session ends.
- The image ships a **`wl-paste` stand-in** (`etc/wl-paste` → `/usr/local/bin/wl-paste`)
  that supports only `-l` and `--type <mime>` and forwards them to the broker.

Residual exposure: anything in the cage can still read a clipboard **image** at any time
during the session (not only on Ctrl+V) — e.g. a screenshot you copied for something else.

### acli (host broker)

acli keeps its OAuth tokens in the host keyring (Secret Service over D-Bus, via
`zalando/go-keyring`; `~/.config/acli` holds only profile metadata). Letting
`org.freedesktop.secrets` through the bus filter would expose the **whole** keyring — the
proxy can't narrow it to acli's items, whose object paths aren't predictable — and a
copy of the tokens in the cage would let an injected prompt walk off with a long-lived
refresh token (and, since Atlassian rotates refresh tokens, a refresh inside the cage
would log the host out). Instead the cage never sees the tokens:

- The wrapper starts a per-session **host broker** (`bin/_cage-acli-broker`, python3) on a
  `0600` socket under `$XDG_RUNTIME_DIR/agent-cage/`, mounted at `/run/cage/acli.sock`.
  The image's **`acli`** (`etc/acli` → `/usr/local/bin/acli`) is a shim that sends its
  argv, cwd and stdin there and relays stdout/stderr/exit code. A shim killed mid-command
  (Ctrl+C, timeout) hangs up, and the broker kills the command.
- The broker runs the host's `acli` under **`bwrap`**: `/usr`, `/etc` ro; network shared;
  new pid/ipc/uts/user namespaces, `--new-session`, empty env; `$HOME` an empty tmpfs with
  only `~/.config/acli` (rw — acli updates it on token refresh) and the cage's rw work
  roots (plus a `--mount-cwd` dir) bound **ro**, with agent-cage's own checkout emptied
  out whenever the session can't see it (§2). File flags (`--body-file …`) therefore
  reach nothing the cage couldn't already read. Paths only the cage has (its private
  `/tmp`) don't exist there — use the scratchpad under `~/tmp`. The command's cwd is the
  shim's when it's under those dirs, else `$HOME`.
- Its session bus is a second, lazily started `xdg-dbus-proxy` with only
  `--talk=org.freedesktop.secrets`. acli itself is trusted not to wander the keyring; the
  filter keeps everything else on the bus (systemd1, portals, …) out of reach.
- Refused before anything runs: any top-level command but `jira`, `confluence`, `admin`,
  `guard`, `auth`, `help` (so no `rovodev` — an agent running on the host — no `config`,
  no `feedback`), and any `auth` subcommand but `status` (logging in/out/switching stays
  on the host).
- Fails closed: without `bwrap`, `xdg-dbus-proxy` or a host `acli`, the command is refused
  with a message; without the broker the shim says so. The broker watches the wrapper's
  pid and, when the session ends, kills running commands and its bus proxy and removes
  both sockets.

Residual exposure: for the session's lifetime the agent can do in Jira/Confluence whatever
your account can (as before), but not beyond it.

### Keyring items for the Cloudflare CLI (host broker)

cf encrypts its login file (shared with the host, §7) with a per-profile key it keeps in
the host keyring, reading and writing it with `secret-tool`. As with acli, the bus filter
can't narrow `org.freedesktop.secrets` to those items, so the cage gets a broker instead
of the bus.

- When `secret-tool` is on the host PATH, the wrapper starts a per-session **host broker**
  (`bin/_cage-secret-broker`, python3) on a `0600` socket under
  `$XDG_RUNTIME_DIR/agent-cage/`, mounted at `/run/cage/secret.sock`. The image's
  **`secret-tool`** (`etc/secret-tool` → `/usr/local/bin/secret-tool`) is a shim that
  sends its arguments and stdin there and relays the answer.
- The broker runs the host's `secret-tool`, and only for
  `lookup | store --label=… | clear` on `service cloudflare account <profile>` — the
  attributes cf addresses its keys by. The command line is rebuilt from those parsed
  parts; anything else is refused with exit 126, never 1, which callers read as "no such
  item" and answer by storing a new key.
- `store` and `clear` are served, not just `lookup`: cf needs them to log in, create a
  profile and log out from the cage, and they add nothing to what the rw mount of the
  login file already allows (replacing a key locks the host out of its login just as
  overwriting the file does).
- The keyring is touched only when cf runs, not at launch, so a locked keyring prompts
  for its password then, on the host. The broker watches the wrapper's pid and removes
  its socket when the session ends.

Residual exposure: the agent can read cf's key and with it the Cloudflare tokens — which
it has to, to run cf — and nothing else in the keyring.

### Headed browser display (nested Weston, on demand)

Some flows need the user to see and use the browser the agent drives (an SSO sign-in, a
captcha). Handing the cage the host Wayland or X11 socket would expose the clipboard, other
windows' input and more, so the browser gets its own compositor instead: a nested **Weston**
running as one window on the host desktop.

- **Broker:** when `weston` is on the host PATH, the host runs a Wayland session
  (`WAYLAND_DISPLAY` + `XDG_RUNTIME_DIR`), and `CAGE_DISPLAY` isn't `0`, the wrapper starts a
  per-session `bin/_cage-display-broker` (python3), mounted at `/run/cage/display.sock`. It
  idles until asked; no window exists until the agent runs `cage-display start`
  (`etc/cage-display` → `/usr/local/bin`). Requests are bare `START`, `STOP`, `STATUS` —
  nothing from the cage reaches the command line, which is fixed:
  `weston --no-config --backend=wayland --shell=kiosk-shell.so --socket=wayland-0
  --width=1280 --height=900 --idle-time=0`.
- **Socket placement:** Weston creates its socket in `$XDG_RUNTIME_DIR`, so the broker runs
  it with `XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR/agent-cage/display-<pid>/` (0700, created by the
  wrapper) and reaches the host compositor by absolute `WAYLAND_DISPLAY` path; `DISPLAY` is
  dropped. That dir, bound read-only at `/run/cage/display`, is the only display endpoint
  the cage sees — Weston's `wayland-0` and its lock, nothing of the host compositor. Both
  binds sit outside the `/run/user/1000` tmpfs, and nothing falls back to `/tmp`.
- **Why Weston:** its Wayland backend binds only `wl_compositor`, `xdg_wm_base`, `wl_seat`,
  `wl_output` and `wl_shm` from the host, never the data-device protocol, so no clipboard or
  drag-and-drop crosses either way. `--no-config` keeps Xwayland off and leaves no config
  file the cage could edit to make Weston launch programs. The kiosk shell has no panel or
  launcher, and Weston has no command socket. Nested niri/sway were rejected: their IPC
  sockets (`niri msg action spawn`, `swaymsg exec`) run arbitrary host commands.
- **Lifecycle:** `START` reuses a running Weston, or clears stale files and starts a new one,
  replying once the socket exists (5 s timeout; a startup failure returns Weston's last log
  line). `STOP` terminates it (kill after 3 s). Closing the window just ends Weston; the
  next `START` brings it back. When the wrapper's pid goes away, the broker stops Weston and
  removes the dir, its socket and its log; Weston also gets `PR_SET_PDEATHSIG`, so it never
  outlives the broker.
- **`WAYLAND_DISPLAY` is not set for the container.** Claude Code reads it to choose
  between OSC 52 and native clipboard tools and to decide whether it can open a browser for
  OAuth, so a global value would change its behaviour (and point at a socket that usually
  doesn't exist). The agent sets it only on the browser command:
  `XDG_SESSION_TYPE=wayland WAYLAND_DISPLAY=/run/cage/display/wayland-0 playwright-cli open --headed --browser chrome <url>`.
  `open` always starts a fresh playwright-cli daemon with the caller's environment.
- **Chrome selects its Ozone backend from `XDG_SESSION_TYPE`.** Playwright launches
  `/opt/google/chrome/chrome` directly (not the `google-chrome` wrapper) with no
  `--ozone-platform` flag, so Chrome's built-in `auto` hint decides, and in Chrome 155 that
  picks Wayland only when `XDG_SESSION_TYPE=wayland`; `WAYLAND_DISPLAY` alone, absolute or
  relative, still gets X11 and "Missing X server or $DISPLAY". `XDG_SESSION_TYPE` is set
  per command like `WAYLAND_DISPLAY`. The alternative, an explicit `--ozone-platform=wayland`
  in a playwright-cli config file, was rejected: `--config` _replaces_ the project's
  `.playwright/cli.config.json` instead of merging with it (only `~/.playwright/cli.config.json`
  merges, underneath, and a project's `launchOptions.args` would replace its args anyway).
  Firefox needs nothing extra: with `WAYLAND_DISPLAY` set and no `DISPLAY` it uses Wayland
  on its own.
- **Profiles:** playwright-cli's default profile is in-memory and dies with the browser;
  `etc/cage-claude.md` tells the agent not to use `--persistent`/`--profile` here, so SSO
  cookies don't outlive the session.
- **Security keys (WebAuthn):** the cage has no `/dev/hidraw*`, and podman can't add a
  device to a running container, so while Weston runs the broker keeps
  `bin/_cage-fido-attach` (python3) running on the host to attach them. The broker takes
  the `cage-display start` client's pidfd (`SO_PEERPIDFD`, race-free) and passes it on; the
  helper joins that process's user namespace (the host user owns it, so it gets mount
  rights there), clones each `/dev/hidrawN` with `open_tree(OPEN_TREE_CLONE)` from a private
  copy of the host mount table, and `move_mount`s it onto a placeholder at the same path in
  the cage's mount namespace. Chrome finds it through sysfs (already visible) and opens the
  node.
  - **FIDO interfaces only:** a node is attached only if its report descriptor has the FIDO
    usage page (`0xF1D0`). A YubiKey's OTP interface can reprogram its slots, and other HID
    devices (keyboards, receivers) carry keystrokes.
  - **Detach on removal:** a bind-mounted device node keeps its major:minor and permissions
    after the device is gone, so it would open whatever device gets that hidraw number next
    (a keyboard receiver, say). The helper listens for kernel uevents (netlink, sender 0 only)
    and detaches a node as soon as its device is removed; a re-plugged key is attached again.
  - **Lifetime:** the helper watches Weston through a pidfd and detaches everything when it
    exits (`STOP`, window closed, session end), on `SIGTERM`, or when the broker dies
    (`PR_SET_PDEATHSIG`). `START` replies `ok <warning>` if attaching failed (kernel < 6.5
    without `SO_PEERPIDFD`, python < 3.12), and the window still opens.
  - **Plug in first:** udev events don't reach the cage, so a browser started before the key
    was plugged in may not notice it; reopen the browser.
  - `CAGE_FIDO=0` (passed as the broker's last argument) turns this off.

Residual exposure: whatever the user types or shows in the nested window (credentials
included) is visible to the cage, which drives the browser anyway. The cage can pop up a
window whenever it likes during the session, and it can't do more than that. While the
window is open the cage has raw CTAP access to the key: anything it asks for still needs a
touch, but a touch meant for the window's sign-in could approve an assertion the agent
requested for another site, and it could set a FIDO PIN on a key that has none.

### mitmproxy (`mitm-run`)

The user's host scripts `~/scripts/enable-mitmproxy` (iptables + transparent `mitmweb`,
run by the user with sudo) and `~/scripts/mitm-run` (`sg mitm -c …`) intercept only
traffic whose socket **fsgid** is the host `mitm` group. With `--network host`, that rule
also sees the cage's sockets, so `mitm-run <cmd>` works in the cage once the cage's
`sg mitm` produces the host `mitm` gid:

- **GID alignment.** The cage can only use host gids inside its keep-id map. Adding the
  `mitm` gid to `/etc/subgid` doesn't work: podman sorts subid ranges by start, so a low
  system gid becomes container gid 0 and shifts every other gid (and needs
  `podman system migrate`). Instead, `enable-mitmproxy` gives the host group the user's
  **last default subgid** (`<subgid start> + 65535`), which keep-id always maps to
  container gid **65536**, the top of its window. The image has `mitm:x:65536:mnj`, so
  `sg mitm` (setuid `newgrp`) works, because `cage-scope` doesn't set `no_new_privs` (§2). Podman also adds 65536 as a supplementary group of
  every cage process, which is harmless because the rule matches only the fsgid. Nothing
  else uses 65536: the sidecar's subids end at 65535 (§8).
- **`USER=mnj`** is set in the image, because podman leaves it unset and `mitm-run`
  checks membership with `id -nG "$USER"`.
- **CA trust.** When the host has `/etc/pki/ca-trust/source/anchors/mitmproxy-ca-cert.pem`,
  the wrapper binds the host's `/etc/pki/ca-trust` read-only over the image's. Then the
  bundle `mitm-run` points `SSL_CERT_FILE` at, and the `NODE_EXTRA_CA_CERTS` file, both
  include the mitmproxy CA. Host and image are both Fedora 43, so the host bundle is a
  drop-in replacement.
- **Reading flows.** `enable-mitmproxy` starts mitmweb with a per-run `web_password` that
  it writes to `~/tmp/mitmweb-token`. The cage reads flows from mitmweb's API on
  `127.0.0.1:8081` with `Authorization: Bearer <token>` (`GET /flows/dump?filter=…`) and
  renders them with the image's `mitmdump -nr -`. POST endpoints (e.g. `/clear`) need an
  XSRF cookie as well and aren't used.

Residual exposure: while `enable-mitmproxy` runs, any cage process can join `mitm`. That
lets it route its own traffic through the user's proxy and read every captured flow,
including the host's own `mitm-run` traffic.

---

## 10. Networking

`--network host` for every cage session and the sidecar. Consequences:

- Bidirectional port-forwarding is free: host apps reachable at `localhost:<port>` from
  the cage, and apps Claude runs in the cage are reachable from the host.
- **Caveat:** parallel sessions share the host's port space — two sessions binding the
  same fixed port collide (user manages this). testcontainers uses random host ports, so
  it's unaffected.
- **Rootless caveat:** rootless Podman cannot bind privileged ports (<1024) by default.
  If Claude needs to serve on 80/443, either use a high port or grant
  `net.ipv4.ip_unprivileged_port_start` on the host. Prefer high ports.
- **Egress is open** (accepted, §2). The future mitigation is an allowlist: adapt
  Anthropic's `init-firewall.sh` (nftables/iptables) to permit only anthropic, npm,
  nuget, github, and the MCP proxy host + registries. Not implemented now; noted so
  the hook exists when revisited.

---

## 11. `limited` handling

The container is already CPU/mem-capped via `podman run --memory/--cpus`, and the host
`limited` (systemd/cgroup-based) won't work inside the container anyway. Resolution:

- The wrapper sets `AGENT_CAGE=1` in every session.
- The user adds one guard line at the top of `~/scripts/limited` (host-side; the dir is
  mounted ro into the cage, so the edit propagates):
  ```bash
  # Inside agent-cage the container is already capped — run the command directly.
  [ -n "$AGENT_CAGE" ] && exec "$@"
  ```

`AGENT_CAGE` also serves as a general "am I in the cage?" marker for any other script,
hook, or shell-prompt customization.

---

## 12. Requirement → mechanism (traceability)

| Original requirement                             | Mechanism                                                              |
| ------------------------------------------------ | ---------------------------------------------------------------------- |
| Host `~/.claude` settings apply                  | `~/.claude` rw bind mount                                              |
| Install tools in cage, persist                   | Baked image + shared volumes (fnm versions, global prefix, caches)     |
| Still use host claude normally                   | Separate `claude-cage` command; host untouched                         |
| Access all of `~/code`                           | `~/code` rw mount                                                      |
| Copy/paste host absolute paths (within `~/code`) | Identical `/home/mnj/code` path via `--userns=keep-id`                 |
| Start from cwd                                   | `podman run -w "$PWD"`                                                 |
| Works like normal, different command             | `claude-cage` wrapper                                                  |
| Symlinks outside `~/code`                        | `~/.local/share/puff/projects` ro mount (covers all puff links)        |
| Access `~/scripts`                               | ro mount, on PATH                                                      |
| Sessions shared both ways                        | Path identity + shared `~/.claude`                                     |
| Notification hook → host                         | host notification broker, click focuses the session's window (§9)      |
| Paste images (Ctrl+V)                            | host image-only clipboard broker + `wl-paste` shim in image (§9)       |
| Formatting hook (nvim)                           | Fedora base + ro mounts of nvim config/data + formatters on PATH       |
| `CLAUDE_NO_FORMAT` etc.                          | Wrapper forwards `--env`                                               |
| Bidirectional port-forward                       | `--network host`                                                       |
| Auth: docker/npm/nuget/.NET user secrets/gh/MCP  | ro config mounts + shared `~/.claude.json` (MCP) + sidecar for docker  |
| Auth: Cloudflare (`cf`)                          | rw mount of `~/.config/cloudflare` + host keyring broker (§7/§9)       |
| Auth: acli                                       | host acli broker (bwrap, keyring-only bus) + `acli` shim in image (§9) |

---

## 13. Known risks & validation checklist

Implement, then verify each of these empirically:

- [x] **Rootless docker sidecar** starts reliably and launches containers. Requires
      rootless-Podman `--privileged` with host devices masked (stale binds of unplugged
      devices dropped on launch — see §8) + a fitted `/etc/subuid`+`/etc/subgid` map; the
      bare no-lifts plan could not mount `/proc`/`/sys` in nested containers. Native
      `overlayfs` storage. This is the highest-risk component.
- [ ] **testcontainers** end-to-end: spin a DB from a test under `~/code`, with
      `DOCKER_HOST` → sidecar socket; verify port reachability and Ryuk cleanup. Ryuk
      verified to start unprivileged against the sidecar socket.
- [ ] **Formatting hook** produces byte-identical output to the host for C#/TS/Lua files.
- [ ] **`.nvmrc` auto-selection** works in Claude's non-interactive Bash shells: `BASH_ENV`
      sources `fnm env` then applies the cwd's `.nvmrc`/`.node-version` with
      `fnm use --install-if-missing` (an unbaked version must be fetched on demand into the
      FNM_DIR volume); verify `node -v` matches `.nvmrc` in a fresh cage, not just after `cd`.
- [ ] **Notifications** from the cage appear on the host desktop.
- [ ] **Clickable notifications**: a `notify.sh` notification sent from the cage is posted by
      the host broker with a click action; clicking it focuses the window that launched the
      session.
- [ ] **Only Notifications reachable on the bus**: `busctl --user list` in the cage shows
      just `org.freedesktop.DBus`, `org.freedesktop.Notifications` and the cage's own name;
      calls to systemd1, secrets, or other interfaces/paths of the notification daemon's
      connection are denied; `/run/user/1000/bus` doesn't exist.
- [ ] **Image paste** (Ctrl+V) works in `claude-cage`; `wl-paste` in the cage returns
      nothing for copied text.
- [ ] **acli**: `acli jira auth status` and a `jira workitem view` work in the cage with
      the host's login; `acli rovodev` and `acli jira auth logout` are refused; a
      `--body-file ~/.ssh/…` path doesn't exist for it; Ctrl+C on a running command stops
      it on the host.
- [ ] **cf**: after `cf auth login` on the host (keyring storage on), `cf auth whoami` in
      the cage shows the same account without a prompt; after an hour both sides are still
      logged in; `secret-tool lookup service cloudflare account default` prints the key
      and `secret-tool lookup service gh account x` is refused with exit 126; `cf auth
      logout` in the cage logs the host out too.
- [ ] **Private `/tmp`**: in the cage `/tmp` is mode 1777 and writable, Claude's scratchpad
      is under `~/tmp/claude-1000` (files appear on both sides), and the host's `/tmp/.X11-unix` and other
      host `/tmp` entries are absent.
- [ ] **Headed browser**: `cage-display start`, then
      `XDG_SESSION_TYPE=wayland WAYLAND_DISPLAY=/run/cage/display/wayland-0 playwright-cli open --headed --browser chrome https://accounts.google.com`
      shows the page in a Weston window (repeat with `--browser firefox`); text
      copied on the host can't be pasted into it and vice versa; `ls /run/cage/display`
      shows only `wayland-0` and its lock; ending the session removes Weston and the dir;
      without `weston` on the host, `cage-display start` explains how to install it. Check
      the flags against `weston --help` on the host Weston version.
- [x] **Security key**: with a YubiKey plugged in, `cage-display start` lists its FIDO
      `/dev/hidrawN` (only that one, not the OTP/keyboard interface), and a WebAuthn sign-in
      in the window's Chrome works with a touch; unplugging the key removes the node at once,
      plugging it back re-adds it; `cage-display stop` or closing the window removes it;
      with `CAGE_FIDO=0` no node appears.
- [ ] **mitmproxy**: with `enable-mitmproxy` running on the host (started before the
      cage), `mitm-run curl -s https://example.com` in the cage succeeds and shows up in
      `/flows/dump` read with the token from `~/tmp/mitmweb-token`; `stat -c %g` on a file
      the command creates prints 65536; plain `curl` isn't captured. In the cage
      `/proc/self/status` shows `NoNewPrivs: 0`, `CapEff: 0…0` and `CapBnd: 00000000800405fb`
      (no `CAP_SYS_ADMIN`).
- [x] **Abstract sockets**: in the cage, connecting to the host's `@/tmp/.X11-unix/X0`
      fails with `EPERM` (without `cage-scope` the X server accepts it), an abstract
      socket served and connected to inside the cage works, and
      `docker run --network host … grep -c X11-unix /proc/net/unix` prints 0.
- [ ] **Sessions** created in the cage are visible/resumable on the host and vice-versa.
- [ ] **Hook/settings ro overlay** holds: cage cannot write `~/.claude/hooks`,
      `settings.json`, `settings.local.json`, `statusline-command.sh` (verify writes fail).
- [ ] **VCS:** commits in the cage carry the correct author (git + jj); GitHub https push
      via `gh` works; ssh-remote push is unavailable (expected).
- [ ] **SELinux:** mounting `~/code` with `label=disable` does **not** relabel the tree or
      change host file labels.
- [ ] **TZ** inside the cage is CET; **`DISABLE_AUTOUPDATER`** prevents in-session updates.
- [ ] **Toolchain extension:** adding a language is a single Dockerfile block that
      survives the daily rebuild.
- [ ] **GHCR pull** works on the host (login if the package is private).
- [ ] **Concurrent writes**: running host-claude + multiple cage sessions simultaneously
      doesn't corrupt `~/.claude/history.jsonl` / sessions (mild risk; observe).
- [ ] **`--userns=keep-id`** yields correct file ownership in `~/code` (no root-owned
      files appearing on host).
- [ ] **`--dangerously-skip-permissions`** runs (must be non-root inside — it is) and
      note the residual circuit-breaker prompts for `.git`/`.claude` writes.
- [ ] **Claude version** in image vs host stays compatible across the daily rebuild.
- [ ] **Image pull rate-limiting** in the wrapper keeps launches fast.
- [ ] **Container record** (§6): for a new session the record appears, names the session's
      container and cgroup, and is gone after the session; a leftover under the same pid does
      not stop a launch; with no runtime directory, an `agent-cage/` that cannot be written,
      or a leftover that cannot be removed, there is no record and a normal launch.

---

## 14. Repo layout

```
agent-cage/
  DESIGN.md                  # this file
  Dockerfile                 # base image (§5)
  docker-sidecar/            # rootless-docker sidecar image (if custom; §8)
  .github/workflows/build.yml# daily build + push to GHCR (§5)
  bin/
    claude-cage              # primary wrapper (§6)
    cage                     # shell + `cage docker {status,stop,reset}` (§6)
    _cage-container-record   # host helper: writes each session's container record (§6)
  tests/                     # `just test`: the container record, with a stand-in podman
  README.md                  # install: put bin/ on PATH; one-time host setup
```

**One-time host setup the README must cover:**

- Put `bin/` on PATH.
- Add the `AGENT_CAGE` guard to `~/scripts/limited` (§11).
- First run pulls the image and starts the sidecar automatically.

---

## 15. Suggested implementation order

1. Base `Dockerfile` + GitHub daily build → pull a working image.
2. `claude-cage` wrapper with mounts/env/flags (no sidecar yet) → confirm Claude runs,
   sessions/settings/notifications/formatting work.
3. `fnm` + `.nvmrc` wiring → confirm node version switching.
4. Rootless-docker sidecar + `DOCKER_HOST` + `cage docker` subcommand → confirm
   testcontainers.
5. Volumes for persistence; resource caps; image pull rate-limiting; `cage` shell.
6. Work through the §13 validation checklist.
