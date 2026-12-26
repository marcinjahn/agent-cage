#!/usr/bin/env bash
# Shared configuration and helpers for the agent-cage wrappers (DESIGN §6-§8).
# Sourced by `claude-cage` and `cage`; not meant to be executed directly.

# --- configuration (override via environment) --------------------------------
CAGE_IMAGE="${CAGE_IMAGE:-ghcr.io/marcinjahn/agent-cage:latest}"
CAGE_SIDECAR_IMAGE="${CAGE_SIDECAR_IMAGE:-docker.io/library/docker:dind-rootless}"

# Per-session resource caps (DESIGN §3). These are ceilings, not reservations: an
# idle session costs nothing extra, so they're sized for one busy session to build
# and test quickly. Protecting the host from many busy sessions at once is the job
# of the shared slice below.
CAGE_MEMORY="${CAGE_MEMORY:-8g}"
CAGE_CPUS="${CAGE_CPUS:-6}"
# Counts threads, not just processes: podman's default of 2048 is exhausted by
# Playwright's Chromium plus a few Node/.NET builds, and every program in the
# cage (claude included) then aborts as soon as it fails to start a thread.
CAGE_PIDS="${CAGE_PIDS:-16384}"

# Combined caps for ALL cage sessions plus the docker sidecar, enforced by a shared
# systemd --user slice they're all placed in (DESIGN §3). MemoryHigh throttles and
# reclaims rather than OOM-killing, so a pile-up of busy sessions slows down
# instead of freezing the desktop. CPUs may be fractional (e.g. 7.5).
CAGE_SLICE="${CAGE_SLICE:-agentcage.slice}"
CAGE_TOTAL_MEMORY="${CAGE_TOTAL_MEMORY:-22G}"
CAGE_TOTAL_CPUS="${CAGE_TOTAL_CPUS:-12}"

# Lazy pull: refresh :latest at most once per this many seconds. Default is once
# a day so day-to-day launches are fast and don't hit the registry; the image is
# rebuilt daily, so a daily check keeps :latest current without per-launch cost.
# An unchanged :latest only costs a cheap digest check; a newer one downloads in
# the background while the session runs the cached image (DESIGN §5). Set to 0 to
# check on every launch, or pass --update / set CAGE_FORCE_PULL=1 to check now and
# wait for the download.
CAGE_PULL_INTERVAL="${CAGE_PULL_INTERVAL:-86400}"

# When 1, cage_lazy_pull checks the registry regardless of CAGE_PULL_INTERVAL.
# Set by the wrappers' --update flag for an on-demand refresh.
CAGE_FORCE_PULL="${CAGE_FORCE_PULL:-0}"

# When 1, cage_lazy_pull never contacts the registry — it uses the locally cached
# image as-is (only a missing image is still pulled, since there's nothing to run
# otherwise). Set by the wrappers' --no-update flag; handy on a slow connection.
# Takes precedence over CAGE_FORCE_PULL.
CAGE_NO_PULL="${CAGE_NO_PULL:-0}"

# When 1, also bind-mount the current dir into the cage (at the same host path) so
# a session can run from a dir OUTSIDE the configured work roots below. Set by the
# wrappers' --mount-cwd flag. Without it, the wrapper refuses to launch from
# outside the roots (the dir wouldn't be mounted and the agent would see nothing).
CAGE_MOUNT_CWD="${CAGE_MOUNT_CWD:-0}"

# Optional sidecar storage driver override ("vfs" if fuse-overlayfs is
# unavailable on the host — DESIGN §8).
CAGE_SIDECAR_STORAGE="${CAGE_SIDECAR_STORAGE:-}"

# Sidecar container + shared volume names.
CAGE_SIDECAR_NAME="agent-cage-docker"
CAGE_VOL_SOCK="agent-cage-sock"
CAGE_VOL_DOCKER_DATA="agent-cage-docker-data"
CAGE_VOL_FNM="agent-cage-fnm"
CAGE_VOL_NPM="agent-cage-npm"
CAGE_VOL_GLOBAL="agent-cage-global"
CAGE_VOL_NVIM_STATE="agent-cage-nvim-state"
CAGE_VOL_NVIM_CACHE="agent-cage-nvim-cache"
CAGE_VOL_PIP_CACHE="agent-cage-pip-cache"
CAGE_VOL_DOTNET="agent-cage-dotnet"
CAGE_VOL_NUGET_HTTP="agent-cage-nuget-http"
CAGE_VOL_CARGO_REGISTRY="agent-cage-cargo-registry"
CAGE_VOL_CARGO_GIT="agent-cage-cargo-git"
CAGE_VOL_MAVEN="agent-cage-maven"
CAGE_VOL_GRADLE="agent-cage-gradle"
CAGE_VOL_CPAK="agent-cage-cpak"

# Container-side fixed paths (single-user; uid 1000 / home /home/mnj).
CAGE_HOME="/home/mnj"
CAGE_SOCK="/sock/docker.sock"

CAGE_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/agent-cage"
CAGE_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/agent-cage"
CAGE_GCLOUD_TOKEN_CACHE="$CAGE_STATE_DIR/gcloud-token"

# Read-only kubectl access is opt-in and host-specific (which clusters, if
# any), so its config lives outside this repo, in the XDG config dir rather
# than checked in — see _cage_kube_config below and DESIGN.md. Off by default
# (set by the wrappers' --kube flag) so a token isn't minted on every launch,
# only sessions that actually asked for cluster access.
CAGE_KUBE_ENABLED="${CAGE_KUBE_ENABLED:-0}"
CAGE_KUBE_CONTEXTS_FILE="${CAGE_KUBE_CONTEXTS_FILE:-$CAGE_CONFIG_DIR/kube-contexts}"
CAGE_KUBE_TOKEN_TTL="${CAGE_KUBE_TOKEN_TTL:-1h}"

# Nested display for headed browsers (DESIGN §9). Each session gets an idle host
# broker when weston is installed and the host runs a Wayland session; Weston
# itself starts only when the agent runs `cage-display start`. Set to 0 to give
# sessions no display broker at all.
CAGE_DISPLAY="${CAGE_DISPLAY:-1}"
# While that Weston window is open, security keys (FIDO interfaces only) are
# attached into the cage so the user can sign in with one there. Set to 0 to
# keep them out.
CAGE_FIDO="${CAGE_FIDO:-1}"

# Each session leaves a record on the host of which container it started and where
# its cgroup is, for host-side tools (DESIGN §6). Set to 0 to write none.
CAGE_CONTAINER_RECORD="${CAGE_CONTAINER_RECORD:-1}"

# Name the wrapper was invoked as (claude-cage / cage), for use in messages.
CAGE_INVOKED_AS="${CAGE_INVOKED_AS:-$(basename "$0")}"

# Host dirs that are bind-mounted rw at the same path inside the cage, so the cwd
# can live under any of them (-w "$PWD" resolves). The wrapper refuses to launch
# from outside these — otherwise podman would create an empty workdir and the agent
# would see none of your files. Keep in sync with the rw work binds in
# _cage_add_mounts.
CAGE_WORK_ROOTS=("$HOME/code" "$HOME/code-private" "$HOME/triage-issues" "$HOME/tmp")

# Where a session launched from $HOME itself runs instead. Such launches are almost
# always quick questions unrelated to the home dir, which isn't (and mustn't be)
# mounted. A fixed dir rather than a fresh one keeps `claude -c`/`-r` working
# across those sessions, since Claude Code keys sessions by cwd.
CAGE_HOME_FALLBACK_DIR="${CAGE_HOME_FALLBACK_DIR:-$HOME/tmp/cage-home}"

# The checkout these wrappers run from. Its bin/ and etc/ run on the host on every
# launch, so a cage that could write to it could rewrite its own sandbox. It is
# therefore hidden from the cage, the docker sidecar and the acli sandbox, even
# when it sits under a work root (DESIGN §2). Only a session launched from inside
# it with --mount-cwd sees it (_cage_repo_exposed).
CAGE_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

# Repo-relative assets (the sidecar's subordinate-id map — DESIGN §8).
CAGE_ETC="$CAGE_REPO/etc"

# Host dirs the docker sidecar bind-mounts (rw, identical path), i.e. the only
# paths `docker run -v` sources can come from. Besides the work, the user's scratch
# dir (which also holds Claude Code's scratchpads, ~/tmp/claude-<uid>), so temp
# files for containers need not live in ~/code. All are already rw in the cage,
# so the docker escape surface stays the same (DESIGN §8).
CAGE_SIDECAR_SHARED_DIRS=("$HOME/code" "$HOME/code-private" "$HOME/tmp")

cage_err() { printf 'agent-cage: %s\n' "$*" >&2; }
cage_die() {
  cage_err "$*"
  exit 1
}

# True (0) when $1 is at or under one of the rw work roots.
_cage_under_work_root() {
  local dir="$1" root
  for root in "${CAGE_WORK_ROOTS[@]}"; do
    case "$dir/" in "$root/"*) return 0 ;; esac
  done
  return 1
}

# True (0) when the cwd is at or under CAGE_REPO. Compared by physical path, as
# CAGE_REPO is, so a symlinked route into the checkout counts too.
_cage_cwd_in_repo() {
  case "$(pwd -P)/" in "$CAGE_REPO/"*) return 0 ;; esac
  return 1
}

# True (0) when this session may see CAGE_REPO: the user launched it from inside
# the checkout and opted in with --mount-cwd, i.e. to work on agent-cage itself.
_cage_repo_exposed() {
  [ "$CAGE_MOUNT_CWD" = "1" ] && _cage_cwd_in_repo
}

# Die when the cwd is inside CAGE_REPO but the session doesn't get to see it: the
# cwd would be an empty, read-only dir in the cage.
cage_require_visible_cwd() {
  _cage_cwd_in_repo || return 0
  _cage_repo_exposed && return 0

  cage_err "refusing to run from $PWD"
  cage_err "  it's inside agent-cage's own checkout ($CAGE_REPO), which is hidden"
  cage_err "  from the cage — the agent would see an empty directory."
  cage_err ""
  cage_err "  To work on agent-cage itself, mount it (read-write) with --mount-cwd:"
  cage_err "      ${CAGE_INVOKED_AS:-claude-cage} --mount-cwd …"
  exit 1
}

# Die unless the cwd is under one of the rw work roots (so -w "$PWD" resolves to a
# real, mounted dir inside the cage rather than an empty one). --mount-cwd
# (CAGE_MOUNT_CWD=1) waives this by binding the cwd in on the fly (see
# _cage_add_mounts), so an outside dir is allowed once the user opts in.
# Launching from $HOME itself (without --mount-cwd) switches to
# CAGE_HOME_FALLBACK_DIR instead. A cwd inside CAGE_REPO needs --mount-cwd even
# though it may sit under a work root (cage_require_visible_cwd).
cage_require_workdir() {
  if [ "$PWD" = "$HOME" ] && [ "$CAGE_MOUNT_CWD" != "1" ]; then
    mkdir -p "$CAGE_HOME_FALLBACK_DIR" && cd "$CAGE_HOME_FALLBACK_DIR" ||
      cage_die "can't switch to $CAGE_HOME_FALLBACK_DIR"
    cage_err "started from ~, running in $CAGE_HOME_FALLBACK_DIR"
  fi
  cage_require_visible_cwd
  _cage_under_work_root "$PWD" && return 0
  [ "$CAGE_MOUNT_CWD" = "1" ] && return 0

  cage_err "refusing to run from $PWD"
  cage_err "  it's outside the cage's work roots (${CAGE_WORK_ROOTS[*]}), so it isn't"
  cage_err "  mounted read-write — the agent would see an empty or read-only directory."
  cage_err ""
  cage_err "  To mount the current directory into the cage (read-write), add --mount-cwd:"
  cage_err "      ${CAGE_INVOKED_AS:-claude-cage} --mount-cwd …"
  exit 1
}

# --- image pull (rate-limited) ------------------------------------------------
# 0 when the registry holds a digest that differs from the local image — i.e. a
# pull would actually download a new image — and 1 when it's up to date. Uses
# skopeo for a cheap, download-free comparison; if skopeo is missing or the check
# is inconclusive it returns 2, and the caller still pulls (never silently keep a
# stale image).
cage_image_outdated() {
  if ! command -v skopeo >/dev/null 2>&1; then
    cage_err "skopeo not installed — can't check the registry cheaply; pulling unconditionally (install skopeo to skip unchanged images)"
    return 2
  fi

  local remote local_digests
  remote="$(skopeo inspect --format '{{ .Digest }}' "docker://$CAGE_IMAGE" 2>/dev/null)" || return 2
  [ -n "$remote" ] || return 2

  # The local image may be known by its manifest digest and/or one or more repo
  # digests; a match against any of them means we already have what's served.
  local_digests="$(podman image inspect \
    --format '{{ .Digest }} {{ range .RepoDigests }}{{ . }} {{ end }}' \
    "$CAGE_IMAGE" 2>/dev/null)" || return 2

  case "$local_digests" in
  *"$remote"*) return 1 ;; # up to date
  *) return 0 ;;           # newer image available
  esac
}

# Sets CAGE_SCOPE_CAPS=1 when the local image's cage-scope drops the caps that
# cage_build_run_args would add. An older image would hand them to the agent (DESIGN §2).
# Doubles as the image-exists check, so it costs no extra podman call.
_cage_inspect_image() {
  CAGE_SCOPE_CAPS="$(podman image inspect \
    --format '{{ index .Labels "agent-cage.scope-drops-caps" }}' "$CAGE_IMAGE" 2>/dev/null)"
}

cage_lazy_pull() {
  local stamp="$CAGE_STATE_DIR/last-pull" now last=0
  mkdir -p "$CAGE_STATE_DIR"
  now="$(date +%s)"

  if ! _cage_inspect_image; then
    cage_err "pulling $CAGE_IMAGE (first run)…"
    podman pull "$CAGE_IMAGE" ||
      cage_die "failed to pull $CAGE_IMAGE — if the package is private, run: podman login ghcr.io"
    echo "$now" >"$stamp"
    _cage_inspect_image || true
    return 0
  fi

  local downloading=0 rc=0
  _cage_bg_pull_report || downloading=1

  # Stay offline: run whatever image we already have, skipping the registry check.
  [ "$CAGE_NO_PULL" = "1" ] && return 0

  # --update: the user asked for the newest image in this very session, so wait.
  if [ "$CAGE_FORCE_PULL" = "1" ]; then
    cage_err "checking for a newer $CAGE_IMAGE…"
    cage_image_outdated || rc=$?
    if [ "$rc" != 1 ]; then
      [ "$rc" = 0 ] && cage_err "newer image available — downloading…"
      # Let podman's pull progress reach the terminal (stdout -> stderr, keeping
      # our stdout clean) so a download isn't a silent stall.
      podman pull "$CAGE_IMAGE" >&2 || cage_err "pull failed; using cached image"
      _cage_inspect_image || true
    fi
    echo "$now" >"$stamp"
    return 0
  fi

  if [ "$downloading" = 1 ]; then
    cage_err "a newer image is still downloading in the background; this session uses the cached one (log: $CAGE_STATE_DIR/pull.log)"
    return 0
  fi

  [ -f "$stamp" ] && last="$(cat "$stamp" 2>/dev/null || echo 0)"
  [ $((now - last)) -ge "$CAGE_PULL_INTERVAL" ] || return 0
  echo "$now" >"$stamp"
  cage_err "checking for a newer $CAGE_IMAGE…"
  cage_image_outdated || rc=$?
  case "$rc" in
  0) cage_err "newer image available — downloading it in the background; this session uses the cached one, the next launch picks up the new one" ;;
  1) return 0 ;;
  *) cage_err "couldn't compare with the registry — refreshing the image in the background; this session uses the cached one" ;;
  esac
  _cage_bg_pull_start
}

# Refresh :latest in a detached job, so a launch never waits for a multi-GB
# download (DESIGN §5). The lock keeps concurrent launches from starting a second
# pull; pull.running tells later launches one is in progress, and pull.status
# hands the outcome to the next launch ("updated" only if the image ID changed).
_cage_bg_pull_start() {
  # shellcheck disable=SC2016 # expanded by the inner bash
  setsid -f bash -c '
    exec 9>"$1/pull.lock"
    flock -n 9 || exit 0
    : >"$1/pull.running"
    before="$(podman image inspect --format "{{.Id}}" "$2" 2>/dev/null)"
    if podman pull "$2" >"$1/pull.log" 2>&1; then
      after="$(podman image inspect --format "{{.Id}}" "$2" 2>/dev/null)"
      if [ "$before" != "$after" ]; then echo updated; else echo unchanged; fi >"$1/pull.status"
    else
      echo failed >"$1/pull.status"
    fi
    rm -f "$1/pull.running"
  ' agent-cage-pull "$CAGE_STATE_DIR" "$CAGE_IMAGE" </dev/null >/dev/null 2>&1 ||
    cage_err "couldn't start the background image download"
}

# Report what a background pull did since the last launch. Returns 1 while one is
# still running. Costs only file tests unless a pull was started.
_cage_bg_pull_report() {
  local dir="$CAGE_STATE_DIR" status=""
  if [ -f "$dir/pull.running" ]; then
    flock -n "$dir/pull.lock" true 2>/dev/null || return 1
    rm -f "$dir/pull.running" # left behind by a job that died (e.g. a reboot)
  fi
  [ -f "$dir/pull.status" ] || return 0
  read -r status <"$dir/pull.status" || true
  rm -f "$dir/pull.status"
  case "$status" in
  updated) cage_err "using the newer image downloaded in the background" ;;
  failed) cage_err "the background image download failed (log: $dir/pull.log); retry with --update" ;;
  esac
  return 0
}

# --- shared slice (combined caps) ---------------------------------------------
# Write the systemd --user slice that every cage container is placed in. The unit
# is rewritten (and systemd reloaded) only when the configured totals change, so
# a normal launch costs one file read. Echoes the slice name for --cgroup-parent;
# fails when systemd --user is unusable, and callers then run unparented.
_cage_slice() {
  command -v systemctl >/dev/null 2>&1 || return 1
  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user" quota want
  local unit="$unit_dir/$CAGE_SLICE"
  quota="$(awk -v c="$CAGE_TOTAL_CPUS" 'BEGIN { printf "%d", c * 100 }')"
  want="$(printf '[Unit]\nDescription=agent-cage sessions + docker sidecar (combined caps)\n\n[Slice]\nMemoryHigh=%s\nCPUQuota=%s%%' \
    "$CAGE_TOTAL_MEMORY" "$quota")"
  if [ "$(cat "$unit" 2>/dev/null)" != "$want" ]; then
    mkdir -p "$unit_dir" && printf '%s\n' "$want" >"$unit" &&
      systemctl --user daemon-reload || return 1
  fi
  printf '%s' "$CAGE_SLICE"
}

# --- run-argument assembly ----------------------------------------------------
# Populates the global RUN_ARGS array with all flags, mounts and envs shared by
# the wrappers and the `cage` shell.
cage_build_run_args() {
  local slice
  if slice="$(_cage_slice)"; then
    RUN_ARGS=(--cgroup-parent="$slice")
  else
    RUN_ARGS=()
    cage_err "couldn't set up $CAGE_SLICE; running without the combined cap"
  fi
  RUN_ARGS+=(
    --rm
    --init                       # catatonit as PID 1: reaps orphaned tool shells and forwards signals; claude is not an init
    --userns=keep-id             # host uid 1000 <-> container uid 1000 (DESIGN §6)
    --network host               # bidirectional port-forwarding (DESIGN §10)
    --security-opt label=disable # do NOT relabel ~/code (~75 GB); DESIGN §7
    # The kernel refuses a fresh /proc mount in a nested pid namespace while any
    # /proc path is overmounted, so podman's masks would break cpak (DESIGN §2).
    --security-opt 'unmask=/proc/*'
    --memory="$CAGE_MEMORY"
    --cpus="$CAGE_CPUS"
    --pids-limit="$CAGE_PIDS"
    -w "$PWD" # start in the same dir -> shared session encoding
  )
  # Lets cage-scope apply Landlock without no_new_privs, so setuid `sg mitm` works;
  # it drops both caps before exec (DESIGN §2).
  if [ "${CAGE_SCOPE_CAPS:-}" = "1" ]; then
    RUN_ARGS+=(--cap-add=SYS_ADMIN --cap-add=SETPCAP)
  else
    cage_err "image predates the mitm-run fix; mitm-run won't work until it's updated (CAGE_FORCE_PULL=1)"
  fi
  _cage_add_mounts
  # Before _cage_add_envs, which exports GH_TOKEN: the helper must not inherit it.
  local cidfile
  if cidfile="$(_cage_container_record_launch)"; then
    RUN_ARGS+=(--cidfile "$cidfile")
  fi
  _cage_add_envs
}

# Append a bind mount, skipping (with a warning) anything missing on the host or
# whose destination is already mounted. A --mount-cwd bind intentionally wins over
# every standard mount beneath it, including read-only overlays, so the user can
# modify any file under the requested cwd. _CAGE_SEEN_DESTS and
# _CAGE_MOUNT_CWD_DEST are locals of _cage_add_mounts that this dynamically-scoped
# helper can see.
_cage_bind() {
  local mode="$1" src="$2" dst="$3"
  if [ ! -e "$src" ]; then
    cage_err "skipping missing mount: $src"
    return 0
  fi
  if [ -n "${_CAGE_MOUNT_CWD_DEST:-}" ] && [ "$dst" != "$_CAGE_MOUNT_CWD_DEST" ]; then
    case "$dst" in
    "$_CAGE_MOUNT_CWD_DEST"/*)
      cage_err "skipping $mode mount of $dst — covered by --mount-cwd"
      return 0
      ;;
    esac
  fi
  if [ -n "${_CAGE_SEEN_DESTS[$dst]:-}" ]; then
    cage_err "skipping $mode mount of $dst — already mounted (${_CAGE_SEEN_DESTS[$dst]})"
    return 0
  fi
  _CAGE_SEEN_DESTS[$dst]="$mode"
  RUN_ARGS+=(-v "$src:$dst:$mode")
}

# Produce the docker config.json to mount, echoing its host path.
#
# The host config delegates GCR / Artifact Registry hosts to the `gcloud`
# credential helper, which can't run in the cage: gcloud isn't installed and its
# refresh token is a long-lived secret we deliberately don't mount (DESIGN §2).
# So, mirroring GH_TOKEN (§7), mint a short-lived OAuth access token on the host
# (where gcloud is authenticated) and bake it into a generated config as a static
# `auths` entry for every gcloud-helper host, dropping those credHelpers so docker
# inside the cage doesn't look for the absent helper. testcontainers reads this to
# pull private images. The token expires in ~1h, but the sidecar caches the image
# after the first pull, so a launch-time token is enough in practice.
# Falls back to the host config untouched when gcloud/jq/token aren't available.
# The token comes from the cache cage_prefetch_creds keeps, not a fresh gcloud
# call: gcloud alone would cost ~1 s per launch.
_cage_docker_config() {
  local host_cfg="$HOME/.docker/config.json" tok base gen="$CAGE_STATE_DIR/docker-config.json"

  if ! command -v jq >/dev/null 2>&1 ||
    ! tok="$(cat "$CAGE_GCLOUD_TOKEN_CACHE" 2>/dev/null)" || [ -z "$tok" ]; then
    printf '%s' "$host_cfg"
    return 0
  fi

  base="$(cat "$host_cfg" 2>/dev/null)"
  [ -n "$base" ] || base='{}'
  mkdir -p "$CAGE_STATE_DIR"

  if printf '%s' "$base" | jq \
    --arg auth "$(printf 'oauth2accesstoken:%s' "$tok" | base64 -w0)" '
      (.credHelpers // {}) as $h
      | .auths = ((.auths // {}) + ($h
          | to_entries | map(select(.value == "gcloud")
          | {key: .key, value: {auth: $auth}}) | from_entries))
      | .credHelpers = ($h | with_entries(select(.value != "gcloud")))
    ' >"$gen" 2>/dev/null; then
    chmod 600 "$gen"
    printf '%s' "$gen"
  else
    printf '%s' "$host_cfg"
  fi
}

# Refresh the cached gcloud access token in the background when it's stale, so
# gcloud runs alongside the sidecar check instead of before the launch. Tokens
# live ~1h; one is reused for 45 min so a session still starts with >=15 min
# left. A failed mint (e.g. logged out) is cached too, as an empty file, for
# 15 min, so it doesn't slow down every launch. _cage_add_mounts waits for it.
cage_prefetch_creds() {
  _CAGE_GCLOUD_PID=""
  command -v gcloud >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
  local f="$CAGE_GCLOUD_TOKEN_CACHE" ttl=2700
  if [ -f "$f" ]; then
    [ -s "$f" ] || ttl=900
    [ $(($(date +%s) - $(stat -c %Y "$f"))) -lt "$ttl" ] && return 0
  fi
  mkdir -p "$CAGE_STATE_DIR"
  (
    umask 077
    gcloud auth print-access-token </dev/null 2>/dev/null >"$f.$$" || : >"$f.$$"
    mv -f "$f.$$" "$f"
  ) &
  _CAGE_GCLOUD_PID=$!
}

# Produce a throwaway, READ-ONLY kubeconfig to mount, echoing its host path.
#
# kubectl's own permissions are enforced server-side (RBAC), not by the
# client — so mounting the host's real kubeconfig read-only would only stop
# the *file* from being edited, not what it can do against the API. Instead,
# mirroring _cage_docker_config above: for each context listed in
# CAGE_KUBE_CONTEXTS_FILE (host-specific, outside this repo — see there), mint
# a short-lived token for a ServiceAccount already bound cluster-side to the
# built-in read-only `view` ClusterRole, and build a kubeconfig entry by entry
# with `kubectl config set-*` — never copying the host context wholesale. Only
# two non-secret fields are pulled from it (the API server URL and its CA
# cert); the auth block is always the freshly minted token, so nothing of the
# host's own auth method (cert, gke-gcloud-auth-plugin, …) ever reaches the
# generated file or the cage. Tokens expire after CAGE_KUBE_TOKEN_TTL;
# re-minted on every launch. Returns empty (no mount) if the config
# file/kubectl/any context is unavailable — kubectl access inside the cage is
# opt-in, not required.
_cage_kube_config() {
  [ "$CAGE_KUBE_ENABLED" = "1" ] || return 0

  local contexts_file="$CAGE_KUBE_CONTEXTS_FILE" gen="$CAGE_STATE_DIR/kubeconfig"
  [ -f "$contexts_file" ] || return 0
  command -v kubectl >/dev/null 2>&1 || return 0

  mkdir -p "$CAGE_STATE_DIR"
  rm -f "$gen"

  local ctx ns sa token server ca_data ca_file first=""
  while IFS=' ' read -r ctx ns sa _; do
    [ -z "$ctx" ] && continue
    case "$ctx" in '#'*) continue ;; esac
    ns="${ns:-agent-cage}"
    sa="${sa:-cage-viewer}"

    token="$(kubectl --context "$ctx" create token "$sa" -n "$ns" --duration "$CAGE_KUBE_TOKEN_TTL" 2>/dev/null)"
    if [ -z "$token" ]; then
      cage_err "kube: couldn't mint a token for $ctx (serviceaccount $ns/$sa) — skipping"
      continue
    fi

    server="$(kubectl --context "$ctx" config view --minify --flatten \
      -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)"
    if [ -z "$server" ]; then
      cage_err "kube: couldn't resolve the API server for $ctx — skipping"
      continue
    fi
    ca_data="$(kubectl --context "$ctx" config view --minify --flatten \
      -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null)"

    KUBECONFIG="$gen" kubectl config set-cluster "$ctx" --server="$server" >/dev/null
    if [ -n "$ca_data" ]; then
      ca_file="$(mktemp "$CAGE_STATE_DIR/kubeconfig-ca.XXXXXX")"
      printf '%s' "$ca_data" | base64 -d >"$ca_file" 2>/dev/null
      KUBECONFIG="$gen" kubectl config set-cluster "$ctx" \
        --certificate-authority="$ca_file" --embed-certs=true >/dev/null
      rm -f "$ca_file"
    fi
    KUBECONFIG="$gen" kubectl config set-credentials "$ctx" --token="$token" >/dev/null
    KUBECONFIG="$gen" kubectl config set-context "$ctx" \
      --cluster="$ctx" --user="$ctx" --namespace="$ns" >/dev/null
    [ -z "$first" ] && first="$ctx"
  done <"$contexts_file"

  [ -s "$gen" ] || return 0
  KUBECONFIG="$gen" kubectl config use-context "$first" >/dev/null 2>&1
  chmod 600 "$gen"
  printf '%s' "$gen"
}

_cage_add_mounts() {
  # Destination dedup for _cage_bind (see there). Local, but bash's dynamic scope
  # lets _cage_bind read it while we're on the stack.
  local -A _CAGE_SEEN_DESTS=()
  local _CAGE_MOUNT_CWD_DEST=""

  # The per-session brokers (bound at the end) take ~0.1 s each to come up, so
  # launch them all now and only wait for their sockets once everything else is
  # assembled.
  local bus_sock notify_sock clip_sock display_dir acli_sock secret_sock
  bus_sock="$(_cage_dbus_proxy_launch)" || bus_sock=""
  notify_sock="$(_cage_notify_broker_launch)" || notify_sock=""
  clip_sock="$(_cage_clip_broker_launch)" || clip_sock=""
  acli_sock="$(_cage_acli_broker_launch)" || acli_sock=""
  secret_sock="$(_cage_secret_broker_launch)" || secret_sock=""
  display_dir="$(_cage_display_broker_launch)" || display_dir=""

  # --mount-cwd: bind the current dir (rw) at the same host path so a session can
  # run from outside the work roots (-w "$PWD" then resolves to real files).
  # Done FIRST so it wins over any standard mount of the same dir below — e.g. in
  # ~/.config/nvim the read-only config mount is skipped in favor of this rw one,
  # instead of colliding. Skipped when the cwd is already under a work root (it's
  # mounted rw there anyway). The docker sidecar still only sees
  # CAGE_SIDECAR_SHARED_DIRS, so testcontainers bind-mounting an ad-hoc cwd won't
  # reach it.
  if [ "$CAGE_MOUNT_CWD" = "1" ] && ! _cage_under_work_root "$PWD"; then
    _CAGE_MOUNT_CWD_DEST="$PWD"
    _cage_bind rw "$PWD" "$PWD"
  fi

  # Named volumes — persist across sessions and image rebuilds (DESIGN §7).
  RUN_ARGS+=(
    -v "$CAGE_VOL_FNM:/opt/fnm"
    -v "$CAGE_VOL_GLOBAL:/opt/cage"
    -v "$CAGE_VOL_NPM:$CAGE_HOME/.npm"
    -v "$CAGE_VOL_NVIM_STATE:$CAGE_HOME/.local/state/nvim"
    -v "$CAGE_VOL_SOCK:/sock"
    # cpak's store: its OverlayFS upperdirs can't live on the cage's own overlay root.
    -v "$CAGE_VOL_CPAK:$CAGE_HOME/.local/share/cpak"
  )

  # Caches that would otherwise start cold in every --rm session. Volumes, not
  # binds of the host's own caches: these hold code that host builds would later
  # run (cargo sources, nupkgs, jars), so a shared rw bind would let the cage plant code
  # outside it. Only chosen subdirs of ~/.cache: the image bakes Copilot's binary
  # into ~/.cache/copilot, which a whole-dir volume would freeze at its first copy.
  RUN_ARGS+=(
    -v "$CAGE_VOL_NVIM_CACHE:$CAGE_HOME/.cache/nvim"
    -v "$CAGE_VOL_PIP_CACHE:$CAGE_HOME/.cache/pip"
    -v "$CAGE_VOL_DOTNET:$CAGE_HOME/.dotnet"
    -v "$CAGE_VOL_NUGET_HTTP:$CAGE_HOME/.local/share/NuGet"
    -v "$CAGE_VOL_CARGO_REGISTRY:$CAGE_HOME/.cargo/registry"
    -v "$CAGE_VOL_CARGO_GIT:$CAGE_HOME/.cargo/git"
    -v "$CAGE_VOL_MAVEN:$CAGE_HOME/.m2/repository"
    -v "$CAGE_VOL_GRADLE:$CAGE_HOME/.gradle"
  )

  # Share the host nuget restore cache (rw) so builds reuse already-downloaded
  # packages instead of re-pulling into an empty volume. uid 1000 maps through
  # --userns=keep-id so writes land back in the host cache with correct
  # ownership; label=disable avoids relabeling the (large) cache dir.
  _cage_bind rw "$HOME/.nuget/packages" "$CAGE_HOME/.nuget/packages"

  # Share the host pnpm store + metadata cache (rw), like nuget above. pnpm
  # hardlinks packages from its content-addressable store into each project's
  # node_modules, which requires the store to be on the SAME filesystem as the
  # project — both these and ~/code are host binds on /home, so the links resolve
  # (a named volume under podman's graphroot would be a different mount and force
  # slow full copies instead). Container pnpm uses the default XDG paths, which
  # equal these, so no PNPM_HOME / store-dir config is needed. Only the `store/`
  # is shared (not all of ~/.local/share/pnpm), keeping the cage's own pnpm global
  # state container-local. mkdir so a fresh host still gets a persistent store.
  mkdir -p "$HOME/.local/share/pnpm/store" "$HOME/.cache/pnpm" 2>/dev/null || true
  _cage_bind rw "$HOME/.local/share/pnpm/store" "$CAGE_HOME/.local/share/pnpm/store"
  _cage_bind rw "$HOME/.cache/pnpm" "$CAGE_HOME/.cache/pnpm"

  # The user's personal scratch dir, which also holds Claude Code's scratchpads
  # (CLAUDE_CODE_TMPDIR, see _cage_add_envs). mkdir so a fresh host still gets it
  # (mirrors the pnpm store below).
  mkdir -p "$HOME/tmp" 2>/dev/null || true
  _cage_bind rw "$HOME/tmp" "$CAGE_HOME/tmp"

  # The work + agent state (rw).
  _cage_bind rw "$HOME/code" "$CAGE_HOME/code"
  _cage_bind rw "$HOME/code-private" "$CAGE_HOME/code-private"
  _cage_bind rw "$HOME/.claude" "$CAGE_HOME/.claude"
  _cage_bind rw "$HOME/.claude.json" "$CAGE_HOME/.claude.json"

  # Hide the wrappers' own checkout (see CAGE_REPO): an empty read-only tmpfs
  # stacked on whichever bind would otherwise expose it.
  _cage_repo_exposed ||
    RUN_ARGS+=(--mount "type=tmpfs,destination=$CAGE_REPO,ro,notmpcopyup")

  # Scratch space the triage-issue skill clones repos into and writes reports to.
  _cage_bind rw "$HOME/triage-issues" "$CAGE_HOME/triage-issues"

  # Read-only reference access to ~/esky (not part of the rw work roots).
  _cage_bind ro "$HOME/esky" "$CAGE_HOME/esky"

  # Host-executed scripts within ~/.claude, overlaid read-only so an injected
  # prompt cannot plant code that later runs on the host as you (DESIGN §2/§7).
  _cage_bind ro "$HOME/.claude/hooks" "$CAGE_HOME/.claude/hooks"
  _cage_bind ro "$HOME/.claude/settings.json" "$CAGE_HOME/.claude/settings.json"
  _cage_bind ro "$HOME/.claude/settings.local.json" "$CAGE_HOME/.claude/settings.local.json"
  _cage_bind ro "$HOME/.claude/statusline-command.sh" "$CAGE_HOME/.claude/statusline-command.sh"

  # Cage-only instructions, loaded as Claude Code's managed CLAUDE.md. ~/.claude is
  # shared with the host, so they can't live in the user's CLAUDE.md.
  _cage_bind ro "$CAGE_ETC/cage-claude.md" "/etc/claude-code/CLAUDE.md"

  # VCS identity (ro) so commits carry the right author; no SSH keys (DESIGN §7).
  # .gitconfig's `includeIf "gitdir:~/code/"` pulls in .gitconfig-code, which is the
  # active config for repos under ~/code (the cage's workspace); mount it too or the
  # include silently no-ops. Both point `core.excludesfile` at a global ignore file
  # (~/.gitignore, ~/.gitignore-code) via absolute paths that match the container
  # home, so mount those ro as well — otherwise git/jj in the cage see no excludes.
  _cage_bind ro "$HOME/.gitconfig" "$CAGE_HOME/.gitconfig"
  _cage_bind ro "$HOME/.gitconfig-code" "$CAGE_HOME/.gitconfig-code"
  _cage_bind ro "$HOME/.gitignore" "$CAGE_HOME/.gitignore"
  _cage_bind ro "$HOME/.gitignore-code" "$CAGE_HOME/.gitignore-code"
  # jj caches each repo's gitoxide trust level under ~/.config/jj/repos/<hash>. A
  # lone file-mount of config.toml lets podman create the parent ~/.config/jj owned
  # by root, so jj (uid 1000) can't write repos/ -> "Failed to determine the secure
  # config for a repo". Mount the host dir rw so it's user-owned (trust records also
  # persist + match the host, since ~/code lives at the same path); config.toml
  # stays ro, nested on top.
  _cage_bind rw "$HOME/.config/jj" "$CAGE_HOME/.config/jj"
  _cage_bind ro "$HOME/.config/jj/config.toml" "$CAGE_HOME/.config/jj/config.toml"

  # Skills' scripts (on PATH).
  _cage_bind ro "$HOME/scripts" "$CAGE_HOME/scripts"
  _cage_bind ro "$HOME/.cargo/bin/puff" "$CAGE_HOME/.cargo/bin/puff"
  # puff symlink target (resolves ~/code symlinks). rw because repos symlink their
  # `my-prds` dir here, and those PRDs are written to from within the cage.
  _cage_bind rw "$HOME/.local/share/puff/projects" "$CAGE_HOME/.local/share/puff/projects"
  # Project registry (config.json: name -> path associations). rw because `puff
  # init`/`link` write to it. Without this, the cage sees its own empty,
  # container-private registry and every `puff link` fails with "not associated
  # with any directory on this machine".
  mkdir -p "$HOME/.config/puff" 2>/dev/null || true
  _cage_bind rw "$HOME/.config/puff" "$CAGE_HOME/.config/puff"

  # nvim config + data (ro) for the formatting hook (DESIGN §9). State is a volume.
  _cage_bind ro "$HOME/.config/nvim" "$CAGE_HOME/.config/nvim"
  _cage_bind ro "$HOME/.local/share/nvim" "$CAGE_HOME/.local/share/nvim"

  # Credentials — mount config FILES (not dirs) for tools that also write caches,
  # so caches land in container-private paths and the tool still works (DESIGN §7).
  [ -n "${_CAGE_GCLOUD_PID:-}" ] && { wait "$_CAGE_GCLOUD_PID" || true; }
  _cage_bind ro "$(_cage_docker_config)" "$CAGE_HOME/.docker/config.json"
  _cage_bind ro "$HOME/.npmrc" "$CAGE_HOME/.npmrc"
  _cage_bind ro "$HOME/.config/NuGet" "$CAGE_HOME/.config/NuGet"
  _cage_bind ro "$HOME/.microsoft/usersecrets" "$CAGE_HOME/.microsoft/usersecrets"
  _cage_bind ro "$HOME/.config/gh" "$CAGE_HOME/.config/gh"
  # Context7 CLI (ctx7) OAuth tokens. Just the credentials file (ro), so the dir
  # is the tool's own writable container path for anything else it caches.
  _cage_bind ro "$HOME/.context7/credentials.json" "$CAGE_HOME/.context7/credentials.json"
  # Cloudflare CLI (cf) login, profiles and their directory bindings. The whole
  # dir, rw: cf rewrites the credentials on every OAuth token refresh, so a
  # read-only or container-private copy would drift from the host's and one side
  # would end up holding a stale refresh token. mkdir so a login made in the cage
  # reaches the host as well. The login file is encrypted; its key comes from the
  # host keyring through the secret broker below.
  mkdir -p "$HOME/.config/cloudflare" 2>/dev/null || true
  _cage_bind rw "$HOME/.config/cloudflare" "$CAGE_HOME/.config/cloudflare"

  # The host's CA trust (ro), once enable-mitmproxy has added its CA there, so TLS
  # intercepted by the host's mitmproxy verifies in the cage too (DESIGN §9).
  if [ -f /etc/pki/ca-trust/source/anchors/mitmproxy-ca-cert.pem ]; then
    _cage_bind ro /etc/pki/ca-trust /etc/pki/ca-trust
  fi

  # Read-only kubectl access (opt-in, see _cage_kube_config) — a generated
  # kubeconfig of short-lived, view-only tokens, never the real one.
  local kube_cfg
  kube_cfg="$(_cage_kube_config)"
  [ -n "$kube_cfg" ] && _cage_bind ro "$kube_cfg" "$CAGE_HOME/.kube/config"

  # A real, writable XDG_RUNTIME_DIR. The cage has no logind to create /run/user/1000,
  # so without this fnm — and anything else that uses the runtime dir — fails (see
  # etc/cage-env.sh). podman can't make a tmpfs root user-owned, so it's root-owned
  # mode 1777 (sticky, like /tmp) rather than the usual 0700; fine for a single-user
  # cage. The bus socket below must live OUTSIDE this tmpfs: a tmpfs at /run/user/1000
  # is stacked on top of, and hides, any bind nested within it.
  RUN_ARGS+=(--tmpfs /run/user/1000:rw,nosuid,nodev)

  # Notifications via a per-session filtered proxy of the host session bus — only
  # org.freedesktop.Notifications is reachable (DESIGN §9). Bound to a sibling path
  # (not $XDG_RUNTIME_DIR/bus) so the runtime tmpfs above doesn't shadow it. The bus
  # address is set only when the proxy is up: no proxy, no bus.
  if [ -n "$bus_sock" ] && _cage_await_socket "$bus_sock" \
    "D-Bus proxy didn't start; desktop notifications disabled in this session"; then
    _cage_bind ro "$bus_sock" "/run/cage/bus"
    RUN_ARGS+=(--env "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/cage/bus")
  fi

  # Clickable notifications: the filtered bus above never delivers click events, so
  # the Claude hooks post through this broker, which focuses the session's
  # terminal window on click (DESIGN §9).
  if [ -n "$notify_sock" ] && _cage_await_socket "$notify_sock" \
    "notification broker didn't start; notifications won't be clickable in this session"; then
    _cage_bind ro "$notify_sock" "/run/cage/notify.sock"
  fi

  # Image-only clipboard paste via a host broker (the cage's wl-paste is a shim
  # talking to it), rather than handing the cage the Wayland socket — which would
  # expose the whole clipboard, text included (DESIGN §9).
  if [ -n "$clip_sock" ] && _cage_await_socket "$clip_sock" \
    "clipboard broker didn't start; image paste won't work in this session"; then
    _cage_bind ro "$clip_sock" "/run/cage/clipboard.sock"
  fi

  # acli via a host broker (the cage's acli is a shim talking to it): its OAuth
  # tokens live in the host keyring, which the filtered bus above doesn't expose.
  if [ -n "$acli_sock" ] && _cage_await_socket "$acli_sock" \
    "acli broker didn't start; acli won't work in this session"; then
    _cage_bind ro "$acli_sock" "/run/cage/acli.sock"
  fi

  # The host keyring, narrowed to the Cloudflare CLI's items, via a host broker
  # (the cage's secret-tool is a shim talking to it): cf encrypts its login file
  # with a key it keeps there (DESIGN §9).
  if [ -n "$secret_sock" ] && _cage_await_socket "$secret_sock" \
    "keyring broker didn't start; cf can't read its login in this session"; then
    _cage_bind ro "$secret_sock" "/run/cage/secret.sock"
  fi

  # On-demand nested Weston for headed browsers (DESIGN §9). The dir holds only
  # the nested compositor's socket; ro so the cage can connect but not plant files.
  if [ -n "$display_dir" ] && _cage_await_socket "$display_dir.sock" \
    "display broker didn't start; headed browsers won't work in this session"; then
    _cage_bind ro "$display_dir" "/run/cage/display"
    _cage_bind ro "$display_dir.sock" "/run/cage/display.sock"
  fi
}

# Wait up to 2 s for a broker's socket to appear, warning with $2 if it doesn't.
# The brokers start concurrently, so their waits overlap.
_cage_await_socket() {
  local _
  for _ in $(seq 1 100); do
    [ -S "$1" ] && return 0
    sleep 0.02
  done
  cage_err "$2"
  return 1
}

# Launch the session's clipboard broker, echoing its socket path (it may not exist
# yet — see _cage_await_socket). It watches $$ — the wrapper, which execs into
# podman — and exits when the session ends.
_cage_clip_broker_launch() {
  command -v python3 >/dev/null || return 1
  local dir="${XDG_RUNTIME_DIR:-/tmp}/agent-cage"
  local sock="$dir/clip-$$.sock"
  mkdir -p -m 700 "$dir" || return 1
  setsid -f python3 "$(dirname "${BASH_SOURCE[0]}")/_cage-clip-broker" "$sock" "$$" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$sock"
}

# Launch the session's notification broker, echoing its socket path. Like the
# clipboard broker it watches $$, and it walks up from $$ to find the terminal
# window to focus.
_cage_notify_broker_launch() {
  command -v python3 >/dev/null && command -v notify-send >/dev/null || return 1
  local dir="${XDG_RUNTIME_DIR:-/tmp}/agent-cage"
  local sock="$dir/notify-$$.sock"
  mkdir -p -m 700 "$dir" || return 1
  setsid -f python3 "$(dirname "${BASH_SOURCE[0]}")/_cage-notify-broker" "$sock" "$$" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$sock"
}

# Launch the session's acli broker, echoing its socket path. Like the clipboard
# broker it watches $$. The host acli it runs may read only what the cage itself
# can: the work roots and a --mount-cwd dir, minus CAGE_REPO unless it's exposed.
_cage_acli_broker_launch() {
  command -v python3 >/dev/null || return 1
  local dir="${XDG_RUNTIME_DIR:-/tmp}/agent-cage"
  local sock="$dir/acli-$$.sock"
  local readable=("${CAGE_WORK_ROOTS[@]}") hidden=()
  [ "$CAGE_MOUNT_CWD" = "1" ] && readable+=("$PWD")
  _cage_repo_exposed || hidden=(--hide "$CAGE_REPO")
  mkdir -p -m 700 "$dir" || return 1
  setsid -f python3 "$(dirname "${BASH_SOURCE[0]}")/_cage-acli-broker" "$sock" "$$" \
    "${hidden[@]}" "${readable[@]}" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$sock"
}

# Launch the session's keyring broker, echoing its socket path. Like the
# clipboard broker it watches $$.
_cage_secret_broker_launch() {
  command -v python3 >/dev/null && command -v secret-tool >/dev/null || return 1
  local dir="${XDG_RUNTIME_DIR:-/tmp}/agent-cage"
  local sock="$dir/secret-$$.sock"
  mkdir -p -m 700 "$dir" || return 1
  setsid -f python3 "$(dirname "${BASH_SOURCE[0]}")/_cage-secret-broker" "$sock" "$$" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$sock"
}

# Launch the session's display broker, echoing the dir its nested Weston will put
# its socket in (the broker's own socket is that path + .sock). Like the
# clipboard broker it watches $$. No /tmp fallback: everything here must stay out
# of anything the cage can see except the two binds.
_cage_display_broker_launch() {
  [ "$CAGE_DISPLAY" = "0" ] && return 1
  command -v python3 >/dev/null && command -v weston >/dev/null || return 1
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] && [ -n "${WAYLAND_DISPLAY:-}" ] || return 1
  local host_wl="$WAYLAND_DISPLAY"
  [[ "$host_wl" == /* ]] || host_wl="$XDG_RUNTIME_DIR/$host_wl"
  [ -S "$host_wl" ] || return 1
  local dir="$XDG_RUNTIME_DIR/agent-cage"
  local ddir="$dir/display-$$"
  mkdir -p -m 700 "$dir" && mkdir -p -m 700 "$ddir" || return 1
  setsid -f python3 "$(dirname "${BASH_SOURCE[0]}")/_cage-display-broker" \
    "$ddir.sock" "$$" "$ddir" "$host_wl" "$dir/display-$$.log" "$CAGE_FIDO" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$ddir"
}

# Launch the session's container record writer, echoing the path for podman's
# --cidfile. Like the clipboard broker it watches $$. No /tmp fallback, as for
# the display broker.
_cage_container_record_launch() {
  [ "$CAGE_CONTAINER_RECORD" = "0" ] && return 1
  command -v python3 >/dev/null || return 1
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] || return 1
  local dir="$XDG_RUNTIME_DIR/agent-cage"
  mkdir -m 700 "$dir" 2>/dev/null || [ -d "$dir" ] || return 1
  [ -w "$dir" ] && [ -x "$dir" ] || return 1
  local cidfile="$dir/container-$$.cid"
  # Leftovers of an ended process with this pid; podman refuses an existing cidfile.
  rm -f "$dir/container-$$.json" "$cidfile" 2>/dev/null || return 1
  [ ! -e "$cidfile" ] && [ ! -L "$cidfile" ] || return 1
  setsid -f python3 "$(dirname "${BASH_SOURCE[0]}")/_cage-container-record" "$dir" "$$" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$cidfile"
}

# Launch the session's filtered D-Bus proxy, echoing its socket path. Like the clipboard
# broker it watches $$ and goes away with the session. Fails closed: without
# xdg-dbus-proxy the cage gets no bus at all.
_cage_dbus_proxy_launch() {
  if ! command -v xdg-dbus-proxy >/dev/null; then
    cage_err "xdg-dbus-proxy not installed; desktop notifications disabled (sudo dnf install xdg-dbus-proxy)"
    return 1
  fi
  local upstream="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/bus}"
  local dir="${XDG_RUNTIME_DIR:-/tmp}/agent-cage" log=""
  local sock="$dir/dbus-$$.sock"
  mkdir -p -m 700 "$dir" || return 1
  [ -n "${CAGE_DBUS_LOG:-}" ] && log="$dir/dbus-$$.log"
  setsid -f "$(dirname "${BASH_SOURCE[0]}")/_cage-dbus-proxy" "$sock" "$$" "$upstream" "$log" \
    </dev/null >/dev/null 2>&1 || return 1
  printf '%s' "$sock"
}

# Echo half of a podman --memory value (e.g. 4g, 512m, 1073741824) in MiB.
_cage_node_heap_mb() {
  local v="${1,,}" num unit bytes
  [[ "$v" =~ ^([0-9]+)([bkmg]?)$ ]] || return 1
  num="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}"
  case "$unit" in
  k) bytes=$((num * 1024)) ;;
  m) bytes=$((num * 1024 * 1024)) ;;
  g) bytes=$((num * 1024 * 1024 * 1024)) ;;
  *) bytes=$num ;;
  esac
  echo $((bytes / 2 / 1024 / 1024))
}

_cage_add_envs() {
  RUN_ARGS+=(
    --env AGENT_CAGE=1                    # cage marker (DESIGN §11)
    # The wrapper's pid, which podman keeps after the exec: the one host process a
    # session can name that sits under its terminal window, so host-side tools can
    # tell which window a session runs in.
    --env "AGENT_CAGE_HOST_PID=$$"
    --env "DOCKER_HOST=unix://$CAGE_SOCK" # -> the sidecar (DESIGN §8)
    # A privileged Ryuk gets every sidecar /dev node copied in, so one host device
    # unplugged since the sidecar started fails each test run. Ryuk only needs the
    # socket, which works unprivileged here (DESIGN §8).
    --env "TESTCONTAINERS_RYUK_CONTAINER_PRIVILEGED=false" # .NET, Java
    --env "TESTCONTAINERS_RYUK_PRIVILEGED=false"           # Node
    --env "XDG_RUNTIME_DIR=/run/user/1000"
    --env "TZ=Europe/Warsaw"
    --env "DISABLE_AUTOUPDATER=1"
    # Scratchpads in ~/tmp/claude-<uid> instead of /tmp/claude-<uid>: the host's
    # /tmp is a tmpfs, so agent scratch (often GBs) would eat RAM. ~/tmp is on
    # disk and bound at the identical path, so host and sidecar see the same files.
    --env "CLAUDE_CODE_TMPDIR=$CAGE_HOME/tmp"
  )

  # nproc and Python's os.cpu_count() report the host's cores, not the --cpus
  # quota, so `make -j$(nproc)`, `xargs -P` etc. would start a worker per host
  # core and thrash the quota. GNU nproc honors OMP_NUM_THREADS; Python 3.13+
  # honors PYTHON_CPU_COUNT. (Node, .NET and Rust already read the quota.)
  local cpus
  cpus="$(awk -v c="$CAGE_CPUS" 'BEGIN { n = int(c); if (n < c) n++; if (n < 1) n = 1; print n }')"
  RUN_ARGS+=(--env "OMP_NUM_THREADS=$cpus" --env "PYTHON_CPU_COUNT=$cpus")

  # V8 sizes its default heap from the cgroup limit, which can be too small for
  # big webpack builds. Half the cage, not more: this applies to EVERY node process
  # (tsserver, eslint, jest workers), and two of them each allowed most of the cage
  # would get the whole session OOM-killed instead of failing with a heap error.
  local heap_mb
  if heap_mb="$(_cage_node_heap_mb "$CAGE_MEMORY")"; then
    RUN_ARGS+=(--env "NODE_OPTIONS=--max-old-space-size=$heap_mb")
  else
    cage_err "can't parse CAGE_MEMORY=$CAGE_MEMORY; leaving Node's default heap limit"
  fi

  # GitHub token for the Copilot CLI and `gh` inside the cage. The host keeps it in
  # the OS keyring (not a file), so it can't be bind-mounted like other creds; we
  # read it out with `gh auth token` and forward it as GH_TOKEN, which both Copilot
  # and gh honor (DESIGN §7). Passed by name (value via the wrapper's own env) so it
  # never lands in podman's argv. Skipped silently if gh is absent/logged out.
  local gh_token
  if gh_token="$(gh auth token 2>/dev/null)" && [ -n "$gh_token" ]; then
    export GH_TOKEN="$gh_token"
    RUN_ARGS+=(--env GH_TOKEN)

    # No SSH keys are mounted (DESIGN §7), so GitHub SSH remotes (git@github.com:…)
    # can't push from the cage. Transparently route github.com over https and
    # authenticate with the forwarded GH_TOKEN via gh's git-credential helper.
    # Injected as cage-only env (not the ro host .gitconfig) so the host keeps
    # using SSH; jj picks it up because git.subprocess=true shells out to git.
    # Two identical insteadOf keys = a git multivar, covering both ssh URL forms.
    RUN_ARGS+=(
      --env "GIT_CONFIG_COUNT=3"
      --env "GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf"
      --env "GIT_CONFIG_VALUE_0=git@github.com:"
      --env "GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf"
      --env "GIT_CONFIG_VALUE_1=ssh://git@github.com/"
      --env "GIT_CONFIG_KEY_2=credential.https://github.com.helper"
      --env "GIT_CONFIG_VALUE_2=!gh auth git-credential"
    )
  fi

  # Forward the host's terminal identity so colors match. Without these, podman
  # defaults TERM to "xterm" and leaves COLORTERM unset, so the agent can't detect
  # truecolor support and downsamples its theme to the 16-color ANSI palette —
  # which the terminal renders with its brighter "bold" variants (the washed-out,
  # "everything brighter" look). Passed by name (value via the wrapper's own env).
  [ -n "${TERM:-}" ] && RUN_ARGS+=(--env TERM)
  [ -n "${COLORTERM:-}" ] && RUN_ARGS+=(--env COLORTERM)

  # Forward any CLAUDE_* set on the host (CLAUDE_NO_FORMAT, CLAUDE_BYPASS_BUILD_SUMMARY, …).
  local name
  for name in $(env | grep -oE '^CLAUDE_[A-Za-z0-9_]+' || true); do
    RUN_ARGS+=(--env "$name")
  done
}

# --- docker sidecar lifecycle (DESIGN §8) -------------------------------------
cage_sidecar_healthy() {
  podman exec "$CAGE_SIDECAR_NAME" docker info >/dev/null 2>&1
}

# Colon-joined host /dev entries to mask in the sidecar: every device node and
# device directory except those rootless dockerd and its containers rely on.
_cage_sidecar_dev_masks() {
  local keep=" null zero full random urandom tty console ptmx pts shm mqueue fuse net fd core hugepages "
  local p masks=""
  for p in /dev/*; do
    case "$keep" in *" ${p#/dev/} "*) continue ;; esac
    [ -L "$p" ] && continue
    [ -c "$p" ] || [ -b "$p" ] || [ -d "$p" ] || continue
    masks+="${masks:+:}$p"
  done
  printf '%s' "$masks"
}

cage_sidecar_start() {
  cage_err "starting docker sidecar ($CAGE_SIDECAR_NAME)…"
  local extra=() run_extra=() slice
  [ -n "$CAGE_SIDECAR_STORAGE" ] && extra+=("--storage-driver=$CAGE_SIDECAR_STORAGE")
  local dir
  for dir in "${CAGE_SIDECAR_SHARED_DIRS[@]}"; do
    # 0700 matches what Claude Code creates for its scratchpad root.
    mkdir -p -m 700 "$dir" 2>/dev/null || true
    run_extra+=(-v "$dir:$dir:rw")
  done
  # Always hidden here, even from a session that sees CAGE_REPO: the sidecar is
  # shared by every session.
  run_extra+=(--mount "type=tmpfs,destination=$CAGE_REPO,ro,notmpcopyup")
  # testcontainers' databases count toward the same combined cap as the sessions.
  slice="$(_cage_slice)" && run_extra+=(--cgroup-parent="$slice")

  # Rootless dind under rootless Podman (DESIGN §8). Mounts ONLY
  # CAGE_SIDECAR_SHARED_DIRS (minus CAGE_REPO) so a docker bind-mount escape is
  # bounded to the same surface as the cage.
  #
  # --privileged is REQUIRED here and, under ROOTLESS Podman, does NOT grant
  # root-on-host: the container still runs entirely within the user's namespace
  # (uid 1000 + the unprivileged subuid block). It lifts the masked-path,
  # dropped-capability, seccomp and read-only-/sys restrictions so the *nested*
  # dockerd can mount fresh /proc and /sys for the containers it launches —
  # without it, container starts fail with `mounting "proc"/"sysfs" ... operation
  # not permitted` and detached/testcontainers never reach "running". The
  # à-la-carte equivalents (--cap-add=all + seccomp/apparmor=unconfined +
  # unmask=all, with or without a writable /sys bind) are NOT enough: the nested
  # sysfs mount still gets EPERM. This is the standard way docker:dind-rootless runs.
  #
  # The device masks are the one deviation from stock --privileged. Privileged
  # bind-mounts every host device node into the sidecar, snapshotted at creation.
  # The nested rootless runc re-binds each of them into every privileged container
  # it launches (e.g. testcontainers' Ryuk), which fails for group-owned nodes
  # (/dev/bus/usb/*, containers/podman#4900) and for nodes hot-unplugged on the
  # host since the sidecar started (a monitor/dock leaves a stale /dev/drm_dp_auxN)
  # — `error creating device nodes: mount src=/dev/... no such file or directory`.
  # Masking them swaps each for /dev/null or an empty tmpfs, which stay valid (a
  # plain --tmpfs is clobbered by privileged's recursive /dev re-bind; an explicit
  # mask survives). The sidecar needs no host hardware. A mask only lasts as long
  # as its host node, though: unlinking a file detaches every mount stacked on it
  # in other mount namespaces, so an unplug strips the mask and leaves a bind to a
  # deleted inode. _cage_sidecar_check spots those and they're dropped on launch.
  #
  # --userns=keep-id aligns the daemon's socket owner with the host uid so cage
  # sessions can use it; but it maps only the host's single 65536-id subuid block
  # into the container, so the image's stock rootless:100000:65536 map is out of
  # range and rootlesskit's newuidmap fails. We mount a fitted subid map instead.
  # A failure here is NON-fatal: the sidecar only powers docker-in-cage
  # (testcontainers etc.). If it won't start we warn and let the caller continue
  # without it, rather than blocking the session from launching entirely.
  if ! podman run -d --name "$CAGE_SIDECAR_NAME" \
    "${run_extra[@]}" \
    --privileged \
    --security-opt label=disable \
    --security-opt "mask=$(_cage_sidecar_dev_masks)" \
    --userns=keep-id \
    --network host \
    --stop-timeout 30 \
    -e "DOCKER_HOST=unix://$CAGE_SOCK" \
    -v "$CAGE_ETC/sidecar-subid:/etc/subuid:ro" \
    -v "$CAGE_ETC/sidecar-subid:/etc/subgid:ro" \
    -v "$CAGE_VOL_SOCK:/sock:U" \
    -v "$CAGE_VOL_DOCKER_DATA:/home/rootless/.local/share/docker" \
    "$CAGE_SIDECAR_IMAGE" \
    --host="unix://$CAGE_SOCK" "${extra[@]}" \
    >/dev/null; then
    cage_err "failed to start docker sidecar"
    return 1
  fi

  local _
  for _ in $(seq 1 30); do
    cage_sidecar_healthy && return 0
    sleep 1
  done
  cage_err "docker sidecar did not become healthy in 30s; inspect with 'cage docker status'"
  return 1
}

# In mountinfo, the root field of a bind whose source was unlinked ends in
# "//deleted" and is followed by the mount point.
_CAGE_STALE_DEV_MARK="//deleted /dev/"

# A sidecar created before a dir joined CAGE_SIDECAR_SHARED_DIRS lacks its mount,
# and one whose host dir was deleted + recreated (e.g. ~/tmp) still
# holds the old, now-detached dir. Either way docker would silently see an empty
# dir, so compare inodes with the host. One created before CAGE_REPO was hidden
# (or by a different checkout) still exposes it.
#
# Runs on every launch, so the health check, the inode reads and the stale-device
# scan share ONE `podman exec` (each costs 0.1-0.2 s). Returns 2 when the sidecar
# isn't running or its daemon doesn't respond, 1 when it's healthy but its mounts
# are stale, 3 when it only holds binds of since-unplugged host devices.
_cage_sidecar_check() {
  local dir inodes rc=0
  inodes="$(podman exec "$CAGE_SIDECAR_NAME" sh -c '
    docker info >/dev/null 2>&1 || exit 99
    [ -z "$(ls -A "$1" 2>/dev/null)" ] || exit 1
    shift
    stat -c %i "$@" || exit 1
    grep -qF "$0" /proc/self/mountinfo && exit 98
    exit 0' "$_CAGE_STALE_DEV_MARK" "$CAGE_REPO" "${CAGE_SIDECAR_SHARED_DIRS[@]}" 2>/dev/null)" || rc=$?
  case "$rc" in
  0 | 98) ;;
  1) return 1 ;; # CAGE_REPO is exposed, or stat: a shared dir is missing inside the sidecar
  *) return 2 ;; # 99 = daemon down; podman's own 125-127 = not running/absent
  esac
  for dir in "${CAGE_SIDECAR_SHARED_DIRS[@]}"; do
    [ -d "$dir" ] || return 1
  done
  [ "$inodes" = "$(stat -c %i "${CAGE_SIDECAR_SHARED_DIRS[@]}")" ] || return 1
  [ "$rc" = 0 ] || return 3
}

# Unmounts the binds of unplugged host devices (see cage_sidecar_start) and
# removes their placeholder nodes, so nested runc no longer tries to copy them.
# In place, unlike a recreate, which would kill other sessions' test containers.
_cage_sidecar_drop_stale_devs() {
  podman exec --user 0 "$CAGE_SIDECAR_NAME" sh -c '
    grep -F "$0" /proc/self/mountinfo | cut -d" " -f5 | while read -r node; do
      umount "$node" && rm -f "$node" || exit 1
    done' "$_CAGE_STALE_DEV_MARK" >/dev/null 2>&1
}

cage_sidecar_ensure() {
  local rc=0
  _cage_sidecar_check || rc=$?
  case "$rc" in
  0) return 0 ;;
  1) cage_err "docker sidecar's mounts are missing or stale; recreating…" ;;
  3)
    _cage_sidecar_drop_stale_devs && return 0
    cage_err "docker sidecar holds binds of unplugged host devices it couldn't drop; recreating…"
    ;;
  *)
    podman container exists "$CAGE_SIDECAR_NAME" &&
      cage_err "docker sidecar present but unhealthy; recreating…"
    ;;
  esac
  podman rm -f "$CAGE_SIDECAR_NAME" >/dev/null 2>&1 || true
  cage_sidecar_start
}

cage_sidecar_status() {
  if ! podman container exists "$CAGE_SIDECAR_NAME"; then
    echo "docker sidecar: not created"
    return 0
  fi
  podman ps -a --filter "name=^${CAGE_SIDECAR_NAME}$" \
    --format 'docker sidecar: {{.Names}} [{{.Status}}]'
  if cage_sidecar_healthy; then
    echo "daemon: healthy ($CAGE_SOCK)"
    podman exec "$CAGE_SIDECAR_NAME" docker version --format \
      'client: {{.Client.Version}}  server: {{.Server.Version}}' 2>/dev/null || true
    if podman exec "$CAGE_SIDECAR_NAME" grep -qF "$_CAGE_STALE_DEV_MARK" /proc/self/mountinfo; then
      echo "host devices: binds of unplugged devices present (dropped on next launch)"
    fi
  else
    echo "daemon: NOT responding"
  fi
}

cage_sidecar_stop() {
  if podman rm -f "$CAGE_SIDECAR_NAME" >/dev/null 2>&1; then
    cage_err "docker sidecar stopped"
  else
    cage_err "docker sidecar was not running"
  fi
}

# The sock volume is left alone: running sessions mount it (`volume rm -f` would
# remove them), and the new daemon replaces the socket inside it, so they reconnect.
#
# Podman drops a volume's record before deleting its files. When that delete
# fails, a volume re-created under the same name silently reuses the leftover
# dir, chowned to the sidecar's root, and its dockerd can't write there. Hence the
# path is derived from the store rather than the (possibly gone) volume record.
cage_sidecar_reset() {
  local data_dir
  data_dir="$(podman info --format '{{.Store.VolumePath}}')/$CAGE_VOL_DOCKER_DATA"
  cage_sidecar_stop
  if podman volume exists "$CAGE_VOL_DOCKER_DATA"; then
    podman volume rm "$CAGE_VOL_DOCKER_DATA" >/dev/null || true
  fi
  if [ -e "$data_dir" ]; then
    podman unshare rm -rf "$data_dir" || true
  fi
  if [ -e "$data_dir" ]; then
    cage_err "couldn't delete $data_dir; not starting the docker sidecar on top of it"
    return 1
  fi
  cage_err "docker sidecar data volume removed"
  cage_sidecar_ensure
}
