# Caching proxy image: Squid with selective TLS interception for an allowlist of public hosts
# (design: docs/design/caching-proxy.md). Build context is this directory (proxy/).
#
# This image is PUBLIC. It holds no secrets: the CA key and the allowlist are mounted at runtime by
# host/systemd/runners-proxy.service, and the config template is rendered by entrypoint.sh.
# The plain-HTTP package mirror list (allowlist/http-hosts.txt) is the one list that is part of the image.
#
# Pins: base image by tag and digest (the same base as the runner image). Squid comes from the
# Ubuntu archive; the host pins this image by digest (PROXY_IMAGE), so what runs only changes when
# the human updates that digest.

FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV DEBIAN_FRONTEND=noninteractive

# Ubuntu archive packages are deliberately not version-pinned: superseded versions disappear from
# the archive and exact pins would break the weekly rebuild. ca-certificates is what Squid uses to
# verify upstream servers (verification is never relaxed, see squid.conf.template).
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        openssl \
        squid-openssl \
    && rm -rf /var/lib/apt/lists/*

# The host mounts files owned by the proxy user's UID (the CA key is root:<UID> 0640), so the UID
# is part of the contract: fail the build if the base image ever changes it. The two directories
# are owned by that user so that new named volumes start with usable permissions.
RUN [ "$(id -u proxy)" = 13 ] \
    && test -x /usr/sbin/squid \
    && test -x /usr/lib/squid/security_file_certgen \
    && install -d -o proxy -g proxy -m 0750 /var/spool/squid /var/lib/squid/ssl_db \
    && install -d -m 0755 /usr/local/lib/squid /etc/squid/ca /etc/squid/allowlist

COPY squid.conf.template /etc/squid/squid.conf.template
COPY allowlist/http-hosts.txt /etc/squid/http-cache-hosts.txt
COPY storeid-github-assets.sh /usr/local/lib/squid/storeid-github-assets
COPY sslcrtd-leaf.sh /usr/local/lib/squid/sslcrtd-leaf
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
# Not COPY --chmod: that needs BuildKit, and the runner host builds with the legacy builder (no buildx plugin).
RUN chmod 0755 /usr/local/lib/squid/storeid-github-assets /usr/local/lib/squid/sslcrtd-leaf /usr/local/bin/entrypoint.sh \
    && command -v openssl >/dev/null

LABEL org.opencontainers.image.title="runner-proxy" \
      org.opencontainers.image.description="Squid caching proxy for the ephemeral runners (TLS interception for an allowlist of public hosts)"

EXPOSE 3128
# UID 13 is the "proxy" user (asserted above); numeric so that the host can resolve it too.
USER 13
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
