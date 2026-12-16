# agent-cage base image (see DESIGN.md §5).
#
# Host-agnostic: contains nothing host-specific. The user's nvim config, mason
# formatters, credentials and VCS identity are bind-mounted at runtime by the
# wrappers (DESIGN §7/§9), never baked in.
#
# Built daily by GitHub Actions and pushed to GHCR. Fedora 43 must match the
# host so that the mounted, ABI-sensitive mason-compiled formatters run.
FROM fedora:43

# Pinned tool versions are intentionally avoided: the daily rebuild tracks
# latest. Channels/minor lines that must stay fixed are set as ARGs here.
ARG DOTNET_CHANNEL=10.0
ARG DOTNET_CHANNEL_9=9.0

# pipefail so a failed `curl` in a `curl … | bash` pipeline aborts the build.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Trim every dnf install: nodocs drops docs, install_weak_deps=False skips
# recommended-but-unneeded deps. The man-db/man-pages layer below overrides nodocs.
# Applies to all other dnf layers below.
RUN echo -e 'tsflags=nodocs\ninstall_weak_deps=False' >> /etc/dnf/dnf.conf

# ---------------------------------------------------------------------------
# 1. System packages
# ---------------------------------------------------------------------------
# libnotify drives the notification hook (neovim is installed separately below,
# from upstream, because Fedora's package lags behind); fuse-overlayfs
# is for the rootless docker sidecar's storage; the build basics let mason/npm
# compile anything not already prebuilt in the mounted data dir. libicu is
# required by the .NET SDK (§2) for globalization — without it dotnet crashes.
# libatomic is required by upstream Node 26 binaries (libatomic.so.1).
# e2fsprogs provides lsattr/chattr for inspecting/setting ext-family file
# attributes. diffutils provides diff/patch/cmp (difft below handles structural
# diffing, but scripts and patch workflows need the classic tools too). The
# network tools (iputils=ping, bind-utils=dig/nslookup/host, iproute=ip/ss,
# traceroute, mtr, nmap, nmap-ncat=nc, tcpdump, socat, whois, net-tools,
# bind-utils, wget, telnet, lsof) cover typical connectivity/DNS debugging.
# vim-common provides xxd for hex dump/patch workflows. time provides the
# standalone /usr/bin/time (GNU time, with -v for peak RSS etc.) — bash's
# built-in `time` keyword doesn't support that. systemd provides coredumpctl
# for inspecting crash dumps. ImageMagick provides magick for image
# conversion/inspection. sqlite provides the sqlite3 CLI. Fedora ships Valkey
# instead of Redis; valkey-compat-redis provides redis-cli (-> valkey-cli).
# ShellCheck provides shellcheck for linting shell scripts. tmux lets the agent
# drive interactive/TUI programs and keep long-running ones in detached sessions.
RUN dnf -y install \
        bash ca-certificates curl tar xz unzip findutils which procps-ng tree \
        fd-find ripgrep \
        git jq \
        perl \
        time \
        systemd \
        bc \
        patchutils \
        libicu \
        libatomic \
        libnotify \
        gcc gcc-c++ make \
        fuse-overlayfs \
        e2fsprogs \
        diffutils patch \
        vim-common \
        ImageMagick \
        sqlite \
        valkey-compat-redis \
        ShellCheck \
        tmux \
        iputils iproute traceroute mtr bind-utils \
        nmap nmap-ncat tcpdump socat whois net-tools wget telnet lsof \
    && dnf clean all

# Install the man command and the standard Linux manual pages despite the global
# nodocs setting above.
RUN dnf -y --setopt=tsflags= install man-db man-pages \
    && dnf clean all

# GitHub CLI from the official repo (tracks latest).
RUN curl -fsSL https://cli.github.com/packages/rpm/gh-cli.repo \
        -o /etc/yum.repos.d/gh-cli.repo \
    && dnf -y install gh \
    && dnf clean all

# Docker CLI (client only — the daemon is the sidecar, DESIGN §8) from Docker's repo.
RUN curl -fsSL https://download.docker.com/linux/fedora/docker-ce.repo \
        -o /etc/yum.repos.d/docker-ce.repo \
    && dnf -y install docker-ce-cli \
    && dnf clean all

# kubectl — latest stable release, single static binary. Client only: the cage
# never gets the host's real (read-write) kubeconfig, only a generated,
# read-only one the wrapper assembles at launch from short-lived tokens (see
# _cage_kube_config in bin/_cage-lib.sh and DESIGN.md §7a) — so no
# cloud-specific exec auth plugin (gke-gcloud-auth-plugin etc.) is needed here.
RUN KUBECTL_VERSION="$(curl -fsSL https://dl.k8s.io/release/stable.txt)" \
    && curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
        -o /usr/local/bin/kubectl \
    && chmod +x /usr/local/bin/kubectl

# Helm — latest release. Binaries live on get.helm.sh (not GitHub release
# assets), so the version comes from the GitHub release tag. Cluster access
# goes through the same read-only kubeconfig as kubectl (--kube).
RUN HELM_VERSION="$(curl -fsSL https://api.github.com/repos/helm/helm/releases/latest | jq -r '.tag_name')" \
    && curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" -o /tmp/helm.tgz \
    && tar -xzf /tmp/helm.tgz -C /usr/local/bin --strip-components=1 linux-amd64/helm \
    && chmod +x /usr/local/bin/helm \
    && rm -f /tmp/helm.tgz

# neovim — latest upstream release (Fedora's package lags a minor version behind).
# Drives the formatting hook (DESIGN §9).
RUN NVIM_URL="$(curl -fsSL https://api.github.com/repos/neovim/neovim/releases/latest \
        | jq -r '.assets[] | select(.name == "nvim-linux-x86_64.tar.gz") | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$NVIM_URL" -o /tmp/nvim.tgz \
    && mkdir -p /opt/nvim \
    && tar -xzf /tmp/nvim.tgz -C /opt/nvim --strip-components=1 \
    && ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim \
    && rm -f /tmp/nvim.tgz

# jj (jujutsu) — latest release, musl static build.
RUN JJ_URL="$(curl -fsSL https://api.github.com/repos/jj-vcs/jj/releases/latest \
        | jq -r '.assets[] | select(.name | test("x86_64-unknown-linux-musl.tar.gz$")) | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$JJ_URL" -o /tmp/jj.tgz \
    && tar -xzf /tmp/jj.tgz -C /usr/local/bin --strip-components=1 ./jj \
    && chmod +x /usr/local/bin/jj \
    && rm -f /tmp/jj.tgz

# just (command runner) — latest release, musl static build.
RUN JUST_URL="$(curl -fsSL https://api.github.com/repos/casey/just/releases/latest \
        | jq -r '.assets[] | select(.name | test("x86_64-unknown-linux-musl.tar.gz$")) | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$JUST_URL" -o /tmp/just.tgz \
    && tar -xzf /tmp/just.tgz -C /usr/local/bin just \
    && chmod +x /usr/local/bin/just \
    && rm -f /tmp/just.tgz

# yq (mikefarah, the Go YAML/JSON processor) — latest release, single static binary.
RUN YQ_URL="$(curl -fsSL https://api.github.com/repos/mikefarah/yq/releases/latest \
        | jq -r '.assets[] | select(.name == "yq_linux_amd64") | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$YQ_URL" -o /usr/local/bin/yq \
    && chmod +x /usr/local/bin/yq

# sops (Mozilla/getsops) — encrypted secrets editor, latest release, single
# static binary.
RUN SOPS_URL="$(curl -fsSL https://api.github.com/repos/getsops/sops/releases/latest \
        | jq -r '.assets[] | select(.name | test("linux\\.amd64$")) | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$SOPS_URL" -o /usr/local/bin/sops \
    && chmod +x /usr/local/bin/sops

# stylua — latest release standalone binary (formatter fallback, DESIGN §9).
RUN STYLUA_URL="$(curl -fsSL https://api.github.com/repos/JohnnyMorganz/StyLua/releases/latest \
        | jq -r '.assets[] | select(.name | test("linux-x86_64.zip$")) | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$STYLUA_URL" -o /tmp/stylua.zip \
    && unzip -o /tmp/stylua.zip stylua -d /usr/local/bin \
    && chmod +x /usr/local/bin/stylua \
    && rm -f /tmp/stylua.zip

# difftastic (difft) — structural diff tool, latest release, musl static build.
RUN DIFFT_URL="$(curl -fsSL https://api.github.com/repos/Wilfred/difftastic/releases/latest \
        | jq -r '.assets[] | select(.name | test("x86_64-unknown-linux-musl.tar.gz$")) | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$DIFFT_URL" -o /tmp/difft.tgz \
    && tar -xzf /tmp/difft.tgz -C /usr/local/bin difft \
    && chmod +x /usr/local/bin/difft \
    && rm -f /tmp/difft.tgz

# bun (JavaScript runtime + package manager) — latest release, single static binary.
RUN BUN_URL="$(curl -fsSL https://api.github.com/repos/oven-sh/bun/releases/latest \
        | jq -r '.assets[] | select(.name == "bun-linux-x64.zip") | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$BUN_URL" -o /tmp/bun.zip \
    && unzip -o /tmp/bun.zip -d /tmp/bun \
    && mv /tmp/bun/bun-linux-x64/bun /usr/local/bin/bun \
    && chmod +x /usr/local/bin/bun \
    && rm -rf /tmp/bun.zip /tmp/bun

# Terraform (HashiCorp IaC) — latest release. The binaries live on
# releases.hashicorp.com (not GitHub release assets), so the version is resolved
# from the GitHub release tag and the matching zip is then fetched.
RUN TF_VERSION="$(curl -fsSL https://api.github.com/repos/hashicorp/terraform/releases/latest \
        | jq -r '.tag_name' | sed 's/^v//')" \
    && curl -fsSL "https://releases.hashicorp.com/terraform/${TF_VERSION}/terraform_${TF_VERSION}_linux_amd64.zip" -o /tmp/terraform.zip \
    && unzip -o /tmp/terraform.zip terraform -d /usr/local/bin \
    && chmod +x /usr/local/bin/terraform \
    && rm -f /tmp/terraform.zip

# OpenTofu (tofu) — Terraform-compatible IaC, latest release, single static binary.
RUN TOFU_URL="$(curl -fsSL https://api.github.com/repos/opentofu/opentofu/releases/latest \
        | jq -r '.assets[] | select(.name | test("_linux_amd64.zip$")) | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$TOFU_URL" -o /tmp/tofu.zip \
    && unzip -o /tmp/tofu.zip tofu -d /usr/local/bin \
    && chmod +x /usr/local/bin/tofu \
    && rm -f /tmp/tofu.zip

# process-compose — Compose-style process orchestrator/scheduler for local dev,
# latest release, single static binary.
RUN PC_URL="$(curl -fsSL https://api.github.com/repos/F1bonacc1/process-compose/releases/latest \
        | jq -r '.assets[] | select(.name == "process-compose_linux_amd64.tar.gz") | .browser_download_url' \
        | head -n1)" \
    && curl -fsSL "$PC_URL" -o /tmp/process-compose.tgz \
    && tar -xzf /tmp/process-compose.tgz -C /usr/local/bin process-compose \
    && chmod +x /usr/local/bin/process-compose \
    && rm -f /tmp/process-compose.tgz

# mitmproxy (mitmdump/mitmproxy/mitmweb) — latest release, standalone binaries.
# Reads flows from the host's mitmweb (`mitm-run`, DESIGN §9).
RUN MITM_VERSION="$(curl -fsSL https://api.github.com/repos/mitmproxy/mitmproxy/releases/latest \
        | jq -r '.tag_name' | sed 's/^v//')" \
    && curl -fsSL "https://downloads.mitmproxy.org/${MITM_VERSION}/mitmproxy-${MITM_VERSION}-linux-x86_64.tar.gz" \
        -o /tmp/mitmproxy.tgz \
    && tar -xzf /tmp/mitmproxy.tgz -C /usr/local/bin mitmdump mitmproxy mitmweb \
    && rm -f /tmp/mitmproxy.tgz

# cpak (OCI application packages, cpak.it) — latest release. Two static
# binaries that must sit in the same directory: cpak looks for cpak-storaged next
# to itself first. Checked against the release's SHA256SUMS. Running packages
# needs the cage's /proc unmasked and the store on a non-overlay volume (DESIGN §7).
RUN CPAK_BASE="https://github.com/Containerpak/cpak/releases/download/$(curl -fsSL https://api.github.com/repos/Containerpak/cpak/releases/latest | jq -r '.tag_name')" \
    && mkdir /tmp/cpak \
    && curl -fsSL "$CPAK_BASE/SHA256SUMS" -o /tmp/cpak/SHA256SUMS \
    && curl -fsSL "$CPAK_BASE/cpak-linux-amd64" -o /tmp/cpak/cpak-linux-amd64 \
    && curl -fsSL "$CPAK_BASE/cpak-storaged-linux-amd64" -o /tmp/cpak/cpak-storaged-linux-amd64 \
    && (cd /tmp/cpak && sha256sum -c --ignore-missing --strict SHA256SUMS) \
    && install -m755 /tmp/cpak/cpak-linux-amd64 /usr/local/bin/cpak \
    && install -m755 /tmp/cpak/cpak-storaged-linux-amd64 /usr/local/bin/cpak-storaged \
    && rm -rf /tmp/cpak

# fnm (node version manager) binary on PATH; node versions live in a volume (§7).
RUN curl -fsSL https://fnm.vercel.app/install \
        | bash -s -- --install-dir /usr/local/bin --skip-shell

# ---------------------------------------------------------------------------
# 2. .NET SDK (DESIGN §5 step 3) — .NET 10 + .NET 9, side-by-side.
# ---------------------------------------------------------------------------
ENV DOTNET_ROOT=/opt/dotnet \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh \
    && bash /tmp/dotnet-install.sh --channel "$DOTNET_CHANNEL" --install-dir /opt/dotnet \
    && bash /tmp/dotnet-install.sh --channel "$DOTNET_CHANNEL_9" --install-dir /opt/dotnet \
    && rm -f /tmp/dotnet-install.sh
# ~/.local/bin holds the native-installed Claude binary; it must be on the ENV
# PATH (not just cage-env.sh) so the exec-form CMD, which runs without a shell
# and never sources BASH_ENV, can resolve `claude`. ~/scripts is here for the
# same reason: claude inherits this PATH and passes it to subprocesses it spawns
# directly (e.g. tools invoking `limited`), which likewise bypass BASH_ENV.
#
# /opt/fnm/aliases/default/bin (fnm's stable "default" node symlink) is here for
# a subtler reason: Claude Code snapshots its own process environment once and
# re-exports that PATH before every Bash-tool command. That snapshot is taken
# from the exec-form CMD's env — which never sourced cage-env.sh — so a node that
# lives only on the per-shell fnm multishell PATH is absent from the snapshot and
# gets clobbered off every command's PATH ("node: command not found"), even
# though interactive/`cage` shells (which re-run `fnm env`) have it. Putting the
# default node on the static PATH makes it survive the snapshot. Project-specific
# versions (.nvmrc/.node-version) still take precedence in shells that source
# cage-env.sh, since fnm prepends the multishell dir ahead of this.
ENV PATH=/home/mnj/.local/bin:/home/mnj/.cargo/bin:/opt/dotnet:/opt/dotnet-tools:/opt/copilot/bin:/opt/ctx7/bin:/opt/cf/bin:/opt/pnpm/bin:/opt/playwright/bin:/opt/cage/bin:/opt/fnm/aliases/default/bin:/home/mnj/scripts:/usr/local/bin:$PATH

# csharpier as a baked global tool (formatter fallback, DESIGN §9). Lives in a
# plain image path (not a volume) so the daily rebuild owns its version.
RUN dotnet tool install --tool-path /opt/dotnet-tools csharpier

# csharp-ls — C# LSP server used by claude's LSP plugin. Same baked-tool path.
# Pinned: 0.29.0+ ships only a net11.0 build, which the .NET 10 SDK refuses to install.
ARG CSHARP_LS_VERSION=0.28.0
RUN dotnet tool install --tool-path /opt/dotnet-tools csharp-ls --version "$CSHARP_LS_VERSION"

# .NET diagnostics tools — inspect runtime counters, collect GC dumps, and decompile assemblies.
RUN dotnet tool install --tool-path /opt/dotnet-tools dotnet-counters \
    && dotnet tool install --tool-path /opt/dotnet-tools dotnet-gcdump \
    && dotnet tool install --tool-path /opt/dotnet-tools ilspycmd

# ---------------------------------------------------------------------------
# 3. User + writable mountpoints
# ---------------------------------------------------------------------------
# uid/gid 1000 mirror the host so --userns=keep-id yields correct file ownership
# in ~/code and identical $PWD resolution (DESIGN §6).
#
# `mitm` is the group the host's enable-mitmproxy intercepts. Its gid 65536 is the
# top of the keep-id window, which maps to the host's last default subgid, where
# enable-mitmproxy puts the host `mitm` group (DESIGN §9).
RUN groupadd -g 1000 mnj \
    && useradd -m -u 1000 -g 1000 -s /bin/bash mnj \
    && groupadd -g 65536 mitm \
    && usermod -aG mitm mnj \
    # Volume mountpoints owned by mnj so podman's copy-up preserves correct
    # ownership and runtime writes (new node versions, npm -g) succeed.
    && mkdir -p /opt/fnm /opt/cage /opt/copilot /opt/ctx7 /opt/cf /opt/pnpm /opt/playwright \
        /home/mnj/.local/bin \
        /home/mnj/.npm \
        /home/mnj/.nuget/packages \
        /home/mnj/.microsoft \
        /home/mnj/.local/state/nvim \
        /home/mnj/.m2/repository \
        /home/mnj/.gradle \
        /home/mnj/.local/share/cpak \
        # Pre-create ~/.config owned by mnj: the cage bind-mounts nested paths
        # (~/.config/jj, nvim, gh, …) but not ~/.config itself, so without this
        # podman auto-creates the parent as root and mnj-owned tools can't write
        # there — e.g. Chrome fails to mkdir ~/.config/google-chrome and aborts.
        /home/mnj/.config \
        # Same reasoning for ~/.kube: the generated read-only kubeconfig is
        # bind-mounted as a nested file (~/.kube/config), not the dir itself.
        /home/mnj/.kube \
        # Same for ~/.local/share/pnpm: only its store/ is bind-mounted, and a
        # root-owned parent makes pnpm fail with EACCES on its global state.
        /home/mnj/.local/share/pnpm \
    && chown -R mnj:mnj /opt/fnm /opt/cage /opt/copilot /opt/ctx7 /opt/cf /opt/pnpm /opt/playwright /home/mnj

# ---------------------------------------------------------------------------
# 4. Shell environment (PATH, fnm, dotnet) — DESIGN §6/§9.
# ---------------------------------------------------------------------------
# Sourced by login/interactive shells via /etc/profile.d and by Claude's
# non-interactive Bash tool via BASH_ENV. Mason bin is first on PATH so the cage
# uses the exact host formatter binaries; baked formatters are the fallback.
COPY --chown=root:root etc/cage-env.sh /etc/cage/env.sh
RUN ln -sf /etc/cage/env.sh /etc/profile.d/cage.sh

# Image-only clipboard paste: a wl-paste stand-in that talks to the host broker
# (bin/_cage-clip-broker) instead of giving the cage the Wayland socket.
COPY --chown=root:root --chmod=755 etc/wl-paste /usr/local/bin/wl-paste

# acli stand-in that runs the host's acli through its broker
# (bin/_cage-acli-broker), so the OAuth tokens stay in the host keyring.
COPY --chown=root:root --chmod=755 etc/acli /usr/local/bin/acli

# secret-tool stand-in that reaches the host keyring through its broker
# (bin/_cage-secret-broker), which serves only the Cloudflare CLI's items.
COPY --chown=root:root --chmod=755 etc/secret-tool /usr/local/bin/secret-tool

# On-demand nested display for headed browsers: asks the host broker
# (bin/_cage-display-broker) to start a Weston window on the user's desktop, and
# reports the security keys attached while it's open.
COPY --chown=root:root --chmod=755 etc/cage-display /usr/local/bin/cage-display

# Entrypoint that Landlock-scopes the cage away from the host's abstract unix
# sockets (host Xwayland etc., shared through --network host) — DESIGN §2.
COPY etc/cage-scope.c /tmp/cage-scope.c
RUN gcc -O2 -Wall -Werror -o /usr/local/bin/cage-scope /tmp/cage-scope.c \
    && rm /tmp/cage-scope.c

# USER: podman doesn't set it, and scripts like mitm-run look the user up by it.
ENV USER=mnj \
    FNM_DIR=/opt/fnm \
    NPM_CONFIG_PREFIX=/opt/cage \
    TZ=Europe/Warsaw \
    DISABLE_AUTOUPDATER=1 \
    COPILOT_AUTO_UPDATE=false

# ---------------------------------------------------------------------------
# 5. Per-user toolchains (node + node-based formatters + Claude Code)
# ---------------------------------------------------------------------------
USER mnj
WORKDIR /home/mnj

# Latest LTS node as the default; per-project versions added on demand into the
# fnm volume at runtime (DESIGN §5 step 4). Baked LTS reaches the fresh volume
# via podman's first-mount copy-up.
RUN eval "$(fnm env --shell bash)" \
    && fnm install --lts \
    && fnm default "$(fnm current)"

# prettier + eslint fallbacks into the cage global prefix (DESIGN §5 step 5/§9).
RUN eval "$(fnm env --shell bash)" \
    && npm install -g prettier eslint

# typescript-language-server (+ typescript) — JS/TS LSP server for claude's LSP
# plugin. Installed into the cage global prefix; expects both binaries on PATH.
RUN eval "$(fnm env --shell bash)" \
    && npm install -g typescript-language-server typescript

# ---------------------------------------------------------------------------
# --- extra toolchains (add here) -------------------------------------------
# To add a language (Rust, Python, Go, …), append ONE self-contained RUN per
# language below. Keep all toolchain installs in this block so the single edit
# is obvious and the daily rebuild picks it up (DESIGN §5 "extensibility").
# ---------------------------------------------------------------------------

# Rust — rustup with the minimal profile (tracks latest stable): rustc, cargo
# and rust-std, without the bulky rust-docs the default profile bundles. The
# rustfmt formatter (DESIGN §9 fallback), clippy, and the rust-analyzer LSP
# server (for claude's LSP plugin) are added back as explicit rustup components.
# CARGO_HOME/RUSTUP_HOME default to ~/.cargo and ~/.rustup, which are
# image layers (no volume covers them) so the daily rebuild owns the version;
# ~/.cargo/bin is added to PATH (ENV above + cage-env.sh). --no-modify-path keeps
# rustup from editing shell profiles, since PATH is managed centrally.
RUN curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --no-modify-path \
    && /home/mnj/.cargo/bin/rustup component add rustfmt clippy rust-analyzer \
    && /home/mnj/.cargo/bin/rustc --version > /home/mnj/.cage-rust-version 2>/dev/null || true

# cargo-nextest (`cargo nextest run`) — upstream's pre-built binary, since
# `cargo install` would compile it from source on every image rebuild. The 0.9
# channel follows new releases without crossing a breaking series.
RUN curl --proto '=https' --tlsv1.2 -fsSL https://get.nexte.st/0.9/linux \
        | tar -xzf - -C /home/mnj/.cargo/bin \
    && /home/mnj/.cargo/bin/cargo nextest --version

# Python — interpreter + pip from Fedora's repo (tracks latest 3.x). dnf needs
# root, so this drops back to USER root and restores USER mnj afterwards.
USER root
RUN dnf -y install python3 python3-pip \
    && dnf clean all
USER mnj

# Ruby — interpreter + rubygems from Fedora's repo (tracks latest 3.x). Same
# root dance as Python since dnf needs root.
USER root
RUN dnf -y install ruby rubygems \
    && dnf clean all
USER mnj

# Java — OpenJDK 25 (the current LTS) + Maven from Fedora's repo. The LTS line
# is pinned rather than java-latest-openjdk so builds target what projects
# actually ship on. Gradle isn't packaged: projects bring it via ./gradlew,
# which only needs the JDK. The Maven repo (~/.m2/repository) and ~/.gradle are
# cache volumes (DESIGN §7). Same root dance as Python since dnf needs root.
USER root
RUN dnf -y install java-25-openjdk-devel maven \
    && dnf clean all
USER mnj

# Playwright CLI (@playwright/cli), for the playwright-cli skill (browser
# automation). The default browser is Google Chrome, installed from Google's RPM
# repo: playwright-cli launches the branded `chrome` channel by DEFAULT when no
# --browser is given (hardcoded `channel ?? "chrome"` in its bundled daemon), so
# without it every default `playwright-cli open` fails with "Chromium
# distribution 'chrome' is not found at /opt/google/chrome/chrome". The chrome
# RPM pulls its own OS libraries, so no shared-lib set is listed explicitly;
# `playwright install chrome` can't do this on Fedora (it only drives apt on
# Debian/Ubuntu). libX11-xcb is the only OS library Playwright's Firefox build
# (installed below) needs beyond what Chrome already pulls in. dnf needs root,
# hence the dance.
USER root
RUN printf '%s\n' \
        '[google-chrome]' \
        'name=google-chrome' \
        'baseurl=https://dl.google.com/linux/chrome/rpm/stable/x86_64' \
        'enabled=1' \
        'gpgcheck=1' \
        'gpgkey=https://dl.google.com/linux/linux_signing_key.pub' \
        > /etc/yum.repos.d/google-chrome.repo \
    && dnf -y install google-chrome-stable libX11-xcb \
    && dnf clean all
USER mnj

# CLI into a dedicated /opt/playwright prefix (image layer, NOT the /opt/cage
# volume) so the daily rebuild owns the version. PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD
# suppresses the bundled-browser download that @playwright/cli's `playwright` dep
# would otherwise run on install — Chromium is covered by the system Chrome
# (above). Firefox (`--browser=firefox`) has to be Playwright's own patched build,
# so it is installed explicitly via the CLI's bundled playwright-core, keeping its
# revision in lockstep with the CLI. chromium-headless-shell (`--browser=chromium`
# headless, and what plain Playwright scripts launch headless by default) is
# installed the same way; Chrome's RPM already provides all its OS libraries.
# Both land in the default
# ~/.cache/ms-playwright (an image layer, no volume covers it). The timeout turns
# a regression of the archive-extraction hang seen on Node 24.16.0+
# (microsoft/playwright#40724) into a build failure instead of a stuck build.
RUN eval "$(fnm env --shell bash)" \
    && PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm install -g --prefix /opt/playwright @playwright/cli \
    && timeout 600 /opt/playwright/lib/node_modules/@playwright/cli/node_modules/.bin/playwright-core install firefox chromium-headless-shell \
    && { /opt/playwright/bin/playwright-cli --version > /home/mnj/.cage-playwright-version 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# --- version-pinned-to-nothing installs (keep these LAST) ------------------
# CACHEBUST: the installs below (Claude Code, Copilot, ctx7, cf, pnpm) are RUN/curl/npm commands whose instruction text never changes, so
# Docker's layer cache replays them unchanged instead of re-fetching whatever's
# actually latest — silently freezing their versions across rebuilds, local or
# CI's daily one, until something above them in the Dockerfile changes.
# Consuming this ARG in the first such RUN forces it, and every RUN after it in
# this stage, to actually re-execute. CI passes the run id; `just build` passes
# the current timestamp. Kept as the last thing before BASH_ENV so busting it
# doesn't cascade into rebuilding the heavier toolchains above (Rust, Chrome, …).
# ---------------------------------------------------------------------------
ARG CACHEBUST=1

# Claude Code — latest, via the native installer (standalone binary, no node
# coupling). Installed under ~/.local/bin (image layer, not a volume) so the
# image owns the version; DISABLE_AUTOUPDATER keeps it from drifting in-session.
RUN : "${CACHEBUST}" && curl -fsSL https://claude.ai/install.sh | bash \
    && /home/mnj/.local/bin/claude --version > /home/mnj/.cage-claude-version 2>/dev/null || true

# GitHub Copilot CLI — latest, into a dedicated /opt/copilot prefix (image layer,
# NOT the /opt/cage volume) so the daily rebuild owns the version; --prefix
# overrides NPM_CONFIG_PREFIX for this one install. The first `copilot` run is
# triggered here so its npm-loader bakes the platform binary into ~/.copilot/pkg
# (an image layer, since ~/.copilot is not a mount) instead of downloading it on
# first use. Auth is NOT baked: the wrapper forwards the host GitHub token as
# GH_TOKEN at runtime (DESIGN §7).
RUN eval "$(fnm env --shell bash)" \
    && npm install -g --prefix /opt/copilot @github/copilot \
    && /opt/copilot/bin/copilot --version > /home/mnj/.cage-copilot-version 2>/dev/null || true

# Context7 CLI (ctx7) — up-to-date library docs for the agents. Latest, into a
# dedicated /opt/ctx7 prefix (image layer, NOT the /opt/cage volume) so the daily
# rebuild owns the version. Auth is NOT baked: the wrapper bind-mounts the host
# ~/.context7/credentials.json read-only at runtime (DESIGN §7).
RUN eval "$(fnm env --shell bash)" \
    && npm install -g --prefix /opt/ctx7 ctx7 \
    && /opt/ctx7/bin/ctx7 --version > /home/mnj/.cage-ctx7-version 2>/dev/null || true

# Cloudflare CLI (cf; the package also installs it as `cloudflare`) — latest,
# into a dedicated /opt/cf prefix (image layer, NOT the /opt/cage volume) so the
# daily rebuild owns the version. Auth is NOT baked: the wrapper bind-mounts the
# host ~/.config/cloudflare at runtime, and the secret-tool stand-in above gets
# cf the key to the login in it (DESIGN §7). `@latest` is spelled out
# because a bare `cf` lets npm fall back to the newest release whose `engines`
# accept the build's node, which can be a long-outdated one.
RUN eval "$(fnm env --shell bash)" \
    && npm install -g --prefix /opt/cf cf@latest \
    && /opt/cf/bin/cf --version > /home/mnj/.cage-cf-version 2>/dev/null || true

# pnpm package manager — latest, into a dedicated /opt/pnpm prefix (image layer,
# NOT the /opt/cage volume) so the daily rebuild owns the version. No auth to
# bake; the content-addressable store is bind-mounted from the host at runtime
# (shared with the host store, on the same fs as ~/code so hardlinks work — see
# _cage-lib.sh / DESIGN §7).
RUN eval "$(fnm env --shell bash)" \
    && npm install -g --prefix /opt/pnpm pnpm \
    && /opt/pnpm/bin/pnpm --version > /home/mnj/.cage-pnpm-version 2>/dev/null || true

# BASH_ENV is set last so it doesn't perturb the build RUNs above; from here on
# every non-interactive bash (Claude's Bash tool, hooks) sources the cage env.
ENV BASH_ENV=/etc/cage/env.sh

LABEL org.opencontainers.image.title="agent-cage" \
      org.opencontainers.image.description="Claude Code in a cage, sandboxed and packed with various dev tools" \
      org.opencontainers.image.source="https://github.com/marcinjahn/agent-cage"

# Tells the wrappers this cage-scope drops the caps they add (DESIGN §2).
LABEL agent-cage.scope-drops-caps="1"
ENTRYPOINT ["/usr/local/bin/cage-scope"]
CMD ["claude", "--dangerously-skip-permissions"]
