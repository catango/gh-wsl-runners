#!/usr/bin/env bash
# Installs pinned, checksum-verified lint tools into a directory (used by CI).
# Usage: scripts/install-lint-tools.sh DEST_DIR
# Locally, `mise install` provides the same versions (keep .mise.toml in step with these pins).
set -euo pipefail

SHELLCHECK_VERSION='0.10.0'
SHELLCHECK_SHA256='6c881ab0698e4e6ea235245f22832860544f17ba386442fe7e9d629f8cbedf87'
ACTIONLINT_VERSION='1.7.12'
ACTIONLINT_SHA256='8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8'
HADOLINT_VERSION='2.15.1'
HADOLINT_SHA256='c7187db94eeeeca956519a6af171adc31453941a1e777961f6e680f697c8c507'

dest=${1:?usage: install-lint-tools.sh DEST_DIR}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$dest"

# fetch URL SHA256 FILE: download and verify before anything is unpacked.
fetch() {
  local url=$1 sha=$2 file=$3
  curl -fsSL --proto '=https' --tlsv1.2 -o "$work/$file" "$url"
  printf '%s  %s\n' "$sha" "$work/$file" | sha256sum -c --quiet -
}

fetch "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.linux.x86_64.tar.xz" \
  "$SHELLCHECK_SHA256" shellcheck.tar.xz
tar -xJf "$work/shellcheck.tar.xz" -C "$work" "shellcheck-v${SHELLCHECK_VERSION}/shellcheck"
install -m 755 "$work/shellcheck-v${SHELLCHECK_VERSION}/shellcheck" "$dest/shellcheck"

fetch "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz" \
  "$ACTIONLINT_SHA256" actionlint.tar.gz
tar -xzf "$work/actionlint.tar.gz" -C "$work" actionlint
install -m 755 "$work/actionlint" "$dest/actionlint"

fetch "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-linux-x86_64" \
  "$HADOLINT_SHA256" hadolint
install -m 755 "$work/hadolint" "$dest/hadolint"

"$dest/shellcheck" --version | sed -n 2p
"$dest/actionlint" -version | head -1
"$dest/hadolint" --version
