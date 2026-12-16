# Runner image: GitHub Actions runner plus its own Docker daemon (DinD), Ubuntu 26.04.
#
# This image is PUBLIC. Never put tokens, keys, internal URLs or personal config in it.
# Build context is this directory (image/).
#
# Run it with --privileged and an anonymous volume on /var/lib/docker (the inner dockerd needs a
# real filesystem there, not overlayfs). entrypoint.sh enforces both.
#
# Pins: base image by tag and digest, Actions runner and gh by SHA-256, Docker packages by exact
# version, Docker's apt key by fingerprint. Each release was at least 14 days old when chosen.

FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG RUNNER_VERSION=2.338.2
ARG RUNNER_SHA256=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
ARG GH_VERSION=2.106.0
ARG GH_SHA256=a476449fa9625413c54a3734eded62e9e480e49f421ff08e7f3b3879c059a033

# Keep in step with DOCKER_CE_VERSION and CONTAINERD_VERSION in install.sh (same engine inside and out).
ARG DOCKER_CE_VERSION=5:29.10.1-1~ubuntu.26.04~resolute
ARG CONTAINERD_VERSION=2.4.2-4~ubuntu.26.04~resolute
ARG DOCKER_BUILDX_VERSION=0.39.1-1~ubuntu.26.04~resolute
ARG DOCKER_COMPOSE_VERSION=5.8.1-1~ubuntu.26.04~resolute
ARG DOCKER_REPO_FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88

ENV DEBIAN_FRONTEND=noninteractive

# Ubuntu archive packages are deliberately not version-pinned: superseded versions disappear from
# the archive and exact pins would break the weekly rebuild. The base digest and the digest pin on
# the host are the controls. libicu78 (the Actions runner needs ICU) is tied to Ubuntu 26.04, so the
# build fails loudly if the base image ever changes underneath it.
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        curl \
        git \
        git-lfs \
        gnupg \
        iproute2 \
        iptables \
        jq \
        libicu78 \
        libkrb5-3 \
        libssl3t64 \
        netcat-openbsd \
        openssl \
        procps \
        python3 \
        python3-pip \
        python3-venv \
        sudo \
        tar \
        unzip \
        xz-utils \
        zip \
        zlib1g \
        zstd \
    && rm -rf /var/lib/apt/lists/*

# Docker Engine, containerd, buildx and compose for the inner daemon, from Docker's apt repo.
# The downloaded key is rejected unless it holds exactly one primary key with the pinned fingerprint.
# The apt packages start nothing here: there is no systemd in the container; entrypoint.sh runs dockerd.
RUN install -d -m 0755 /etc/apt/keyrings \
    && curl -fsSL --proto '=https' --tlsv1.2 -o /etc/apt/keyrings/docker.asc \
        https://download.docker.com/linux/ubuntu/gpg \
    && fpr=$(GNUPGHOME=$(mktemp -d) gpg --batch --show-keys --with-colons /etc/apt/keyrings/docker.asc \
        | awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }') \
    && [ "$fpr" = "$DOCKER_REPO_FPR" ] \
    && printf '%s\n' \
        'Types: deb' \
        'URIs: https://download.docker.com/linux/ubuntu' \
        'Suites: resolute' \
        'Components: stable' \
        'Architectures: amd64' \
        'Signed-By: /etc/apt/keyrings/docker.asc' \
        >/etc/apt/sources.list.d/docker.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        "docker-ce=${DOCKER_CE_VERSION}" \
        "docker-ce-cli=${DOCKER_CE_VERSION}" \
        "containerd.io=${CONTAINERD_VERSION}" \
        "docker-buildx-plugin=${DOCKER_BUILDX_VERSION}" \
        "docker-compose-plugin=${DOCKER_COMPOSE_VERSION}" \
    && rm -rf /var/lib/apt/lists/*

# GitHub CLI from the release tarball: the Ubuntu archive only carries a far older version.
RUN curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/gh.tar.gz \
        "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz" \
    && echo "${GH_SHA256}  /tmp/gh.tar.gz" | sha256sum -c --quiet - \
    && tar -xzf /tmp/gh.tar.gz -C /tmp \
    && install -m 0755 "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" /usr/local/bin/gh \
    && rm -rf /tmp/gh.tar.gz "/tmp/gh_${GH_VERSION}_linux_amd64"

# User "runner" (uid 1001 like GitHub-hosted runners) with passwordless sudo and docker access.
# Ubuntu base images ship an "ubuntu" user on uid 1000; it is not needed.
RUN if id ubuntu >/dev/null 2>&1; then userdel -r ubuntu; fi \
    && useradd --create-home --uid 1001 --shell /bin/bash runner \
    && usermod -aG docker runner \
    && echo 'runner ALL=(ALL) NOPASSWD:ALL' >/etc/sudoers.d/runner \
    && chmod 0440 /etc/sudoers.d/runner \
    && install -d -o runner -g runner /home/runner/actions-runner /opt/hostedtoolcache

# Actions runner, unpacked as the runner user. The build fails here if the runner cannot start
# (for example a missing shared library), because it runs --version at the end.
USER 1001
WORKDIR /home/runner/actions-runner
RUN curl -fsSL --proto '=https' --tlsv1.2 -o /tmp/runner.tar.gz \
        "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    && echo "${RUNNER_SHA256}  /tmp/runner.tar.gz" | sha256sum -c --quiet - \
    && tar -xzf /tmp/runner.tar.gz \
    && rm /tmp/runner.tar.gz \
    && ./bin/Runner.Listener --version
# The entrypoint needs root to start dockerd; it drops to "runner" itself (see entrypoint.sh).
# hadolint ignore=DL3002
USER 0

ENV AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache

# Inner daemon config: registry mirror on the outer daemon's docker0 (172.31.0.1:5000).
COPY docker-daemon.json /etc/docker/daemon.json
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
# Not COPY --chmod: that needs BuildKit, and the runner host builds with the legacy builder (no buildx plugin).
RUN chmod 0755 /usr/local/bin/entrypoint.sh

LABEL org.opencontainers.image.title="runner-ubuntu-26.04" \
      org.opencontainers.image.description="Ephemeral GitHub Actions runner with Docker-in-Docker on Ubuntu 26.04" \
      gh-runners.proxy-trust="1"

# Starts as root (needs to start dockerd), runs the Actions runner as "runner".
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
